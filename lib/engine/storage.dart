import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

part 'resume_storage.dart';
part 'publish.dart';
part 'drop_source.dart';
part 'replacement.dart';
part 'sync_apply.dart';

typedef Json = Map<String, dynamic>;

void checkSyncEntry(String path) => _checkDropEntry(path);

// Only for previously resolved paths inside the app's private inbox and
// attachment store. Use the same exclusive move for staging and rollback.
Future<void> movePrivateFile(File source, File destination) =>
    _publish(source.path, destination.path);

const _inlineHashLimit = 64 * 1024;

// File transfers already know the length from a stat. Avoid spawning two
// isolates per tiny attachment. The hint only selects a strategy: always
// read through EOF, even if a file is replaced after the stat.
Future<String> fileSha256(String absolutePath, {int? sizeHint}) async {
  if (sizeHint != null && sizeHint >= 0 && sizeHint <= _inlineHashLimit) {
    final data = BytesBuilder(copy: false);
    await for (final chunk in File(absolutePath).openRead()) {
      if (chunk.length > _inlineHashLimit - data.length) {
        return _backgroundDigest(absolutePath);
      }
      data.add(chunk);
    }
    return sha256.convert(data.takeBytes()).toString();
  }
  return _backgroundDigest(absolutePath);
}

Future<String> _backgroundDigest(String absolutePath) => Isolate.run(
  () async =>
      (await sha256.bind(File(absolutePath).openRead()).first).toString(),
);

String randomKey() {
  final random = Random.secure();
  return List.generate(
    32,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

String checkedName(String value) {
  if (value.trim().isEmpty ||
      value.length > 245 ||
      value.endsWith('.') ||
      value.endsWith(' ') ||
      value.toLowerCase().startsWith('.syncdesk-') ||
      RegExp(
        r'[<>:"/\\|?*\x00-\x1f\u202a-\u202e\u2066-\u2069]',
      ).hasMatch(value) ||
      RegExp(
        r'^(con|prn|aux|nul|com\d|lpt\d)(\.|$)',
        caseSensitive: false,
      ).hasMatch(value)) {
    throw const FormatException('名称无效或包含保留字符');
  }
  return value;
}

String joinPath(String path, String name) =>
    path.isEmpty ? checkedName(name) : '$path/${checkedName(name)}';

class Share {
  Share(this.root, {void Function()? onChange, this.onResumeScan})
    : _onChange = onChange;
  final Directory root;
  final void Function()? _onChange;
  // Optional local instrumentation, without file names or content. A scan
  // measures checkpoint validation only, excluding the final whole-file hash.
  final void Function(int bytesRead, Duration elapsed)? onResumeScan;
  static final _inFlight = <String>{};

  // Protocol paths always use / and are relative to a single explicitly shared tree.
  Future<String> resolve(String relative, {bool allowRoot = false}) async {
    if (relative.isEmpty && !allowRoot) throw const FormatException('请选择文件');
    final base = await root.resolveSymbolicLinks();
    var path = base;
    if (relative.isNotEmpty) {
      for (final segment in relative.split('/')) {
        path = p.join(path, checkedName(segment));
        final type = await FileSystemEntity.type(path, followLinks: false);
        if (type == FileSystemEntityType.link) {
          throw const FormatException('不允许访问链接');
        }
        if (type != FileSystemEntityType.notFound) {
          final target = await File(path).resolveSymbolicLinks();
          if (!p.isWithin(base, target)) throw const FormatException('不在共享目录内');
        }
      }
    }
    return path;
  }

  Future<List<Json>> list(String dir) => _list(dir, strict: false);
  Future<List<Json>> listForCopy(String dir) => _list(dir, strict: true);

  Future<List<Json>> _list(String dir, {required bool strict}) async {
    final directory = Directory(await resolve(dir, allowRoot: true));
    final result = <Json>[];
    // Bound outstanding metadata requests, preserving enumeration order.
    // A large folder should neither serialize every stat nor enqueue them all.
    final batch = <(FileSystemEntity, String)>[];
    Future<void> flush() async {
      final stats = await Future.wait(batch.map((item) => item.$1.stat()));
      for (int i = 0; i < stats.length; i++) {
        final info = stats[i];
        if (info.type != FileSystemEntityType.directory &&
            info.type != FileSystemEntityType.file) {
          if (strict) throw const FormatException('文件类型不支持拖入');
          continue;
        }
        result.add(_describe(dir, batch[i].$2, info));
      }
      batch.clear();
    }

    await for (final item in directory.list(followLinks: false)) {
      if (strict) {
        // Browsing can filter unsupported entries. Copying must never report
        // a complete folder after silently omitting one of its children.
        _checkDropEntry(item.path);
        if (item is Link) throw const FormatException('拖入的文件夹包含链接');
      }
      if (item is Link) continue;
      final name = p.basename(item.path);
      try {
        checkedName(name);
      } on FormatException {
        if (strict) rethrow;
        continue;
      }
      batch.add((item, name));
      if (batch.length == 16) await flush();
    }
    if (batch.isNotEmpty) await flush();
    return result;
  }

  // A file-system event is only a hint. Apply the same path, link and type
  // checks as for ordinary browsing before exposing the current entry.
  Future<Json?> child(String dir, String name) async {
    try {
      final target = await resolve(joinPath(dir, name));
      final info = await FileStat.stat(target);
      if (info.type == FileSystemEntityType.file ||
          info.type == FileSystemEntityType.directory) {
        return _describe(dir, name, info);
      }
    } on FormatException {
      // A regular entry can have been replaced by a link.
    } on FileSystemException {
      // The entry can vanish between type() and resolveSymbolicLinks().
      // Its parent is still a valid view.
    }
    return null;
  }

  Json _describe(String dir, String name, FileStat info) => {
    'name': name,
    'path': joinPath(dir, name),
    'dir': info.type == FileSystemEntityType.directory,
    'size': info.type == FileSystemEntityType.directory ? 0 : info.size,
    'time': info.modified.millisecondsSinceEpoch,
  };

  Future<void> change(String action, String path, String? newName) async {
    final source = await resolve(path);
    final dir = await FileSystemEntity.isDirectory(source);
    final FileSystemEntity entity = dir ? Directory(source) : File(source);
    if (action == 'trash') {
      final trash = await Directory(
        p.join(await root.resolveSymbolicLinks(), '.syncdesk-trash'),
      ).create();
      if (await FileSystemEntity.isLink(trash.path) ||
          !p.isWithin(
            await root.resolveSymbolicLinks(),
            await trash.resolveSymbolicLinks(),
          )) {
        throw const FormatException('回收站路径无效');
      }
      await entity.rename(
        p.join(
          trash.path,
          '${DateTime.now().microsecondsSinceEpoch}-${p.basename(source)}',
        ),
      );
      _onChange?.call();
      return;
    }
    final target = action == 'move'
        ? p.join(await resolve(newName!, allowRoot: true), p.basename(source))
        : action == 'rename'
        ? p.join(p.dirname(source), checkedName(newName!))
        : source;
    if (await FileSystemEntity.type(target, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const FormatException('同名文件或目录已存在');
    }
    if (action == 'mkdir') {
      await Directory(target).create();
    } else if (action == 'rename' || action == 'move') {
      if (dir && p.isWithin(source, target)) {
        throw const FormatException('无法将文件夹移入自身');
      }
      await entity.rename(target);
    } else {
      throw const FormatException('操作无效');
    }
    _onChange?.call();
  }

  Future<void> write(
    String path,
    Stream<List<int>> bytes,
    int length, {
    void Function(int)? progress,
  }) async {
    final dest = await resolve(path);
    final key = dest.toLowerCase();
    if (length < 0) throw const FormatException('文件大小未知');
    if (!_inFlight.add(key)) throw const ResumeBusy();
    final partial = File(
      p.join(p.dirname(dest), '.syncdesk-${randomKey()}.part'),
    );
    try {
      if (await FileSystemEntity.type(dest, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const FormatException('同名文件已存在，请先重命名');
      }
      await partial.create(exclusive: true);
      var count = 0;
      final sink = partial.openWrite();
      try {
        await sink.addStream(
          bytes.map((chunk) {
            count += chunk.length;
            if (count > length) throw const FormatException('文件长度异常');
            progress?.call(count);
            return chunk;
          }),
        );
      } catch (_) {
        try {
          await sink.close();
        } catch (_) {}
        rethrow;
      }
      await sink.close();
      if (count != length) throw const FormatException('传输中断，请重试');
      if (await FileSystemEntity.type(dest, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const FormatException('同名文件已存在');
      }
      await _publish(partial.path, dest);
      _onChange?.call();
    } finally {
      _inFlight.remove(key);
      if (await partial.exists()) await partial.delete();
    }
  }
}

(int, int)? byteRange(String? header, int length) {
  if (header == null) return (0, length);
  final m = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header);
  if (m == null || length == 0) return null;
  final left = m[1]!, right = m[2]!;
  final from = left.isEmpty
      ? max(0, length - (int.tryParse(right) ?? 0))
      : int.tryParse(left) ?? -1;
  final end = left.isEmpty || right.isEmpty
      ? length
      : min(length, (int.tryParse(right) ?? -1) + 1);
  if (from < 0 || from >= end || from >= length) return null;
  return (from, end);
}
