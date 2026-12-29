import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'storage.dart';

/// A live source index, separate from a pair's durable common baseline. An
/// expired cursor causes a complete response, never a synthetic deletion.
class SyncIndex {
  SyncIndex({this.digest = fileSha256});
  final Future<String> Function(String) digest;
  final _trees = <(Share, String), _Tree>{};
  final _queue = <Completer<void>>[];
  int _running = 0;

  Future<Json> scan(
    Share share,
    String path, {
    String? cursor,
    bool force = false,
  }) async {
    final key = (share, path);
    var tree = _trees.remove(key);
    if (tree == null) {
      if (_trees.length >= 12) {
        final oldest = _trees.keys
            .where((k) => _trees[k]!.reading == null)
            .firstOrNull;
        if (oldest == null) throw const FormatException('正在检查其他同步目录，请稍候');
        _trees.remove(oldest)!.close();
      }
      tree = _Tree(share, path, digest);
    }
    _trees[key] = tree;
    tree.idle?.cancel();
    void retire() {
      if (_trees[key] == tree) _trees.remove(key);
      tree!.close();
    }

    try {
      // A manual check must not be satisfied by an earlier idle poll.
      if (force && tree.reading != null) {
        await tree.reading;
        tree.idle?.cancel();
      }
      final result = tree.reading ??= _read(tree, force, cursor == null);
      try {
        await result;
      } finally {
        if (tree.reading == result) tree.reading = null;
      }
      tree.checkOpen();
      return tree.response(cursor);
    } catch (_) {
      // An interrupted or inaccessible listing is unsafe to diff. Discard
      // the live cursor, leaving the caller's last good baseline untouched.
      retire();
      rethrow;
    } finally {
      if (!tree.closed && tree.reading == null) {
        tree.idle?.cancel();
        tree.idle = Timer(const Duration(seconds: 90), retire);
      }
    }
  }

  Future<void> _read(_Tree tree, bool force, bool initial) async {
    if (_running >= 2) {
      final wait = Completer<void>();
      _queue.add(wait);
      await wait.future;
    }
    _running++;
    try {
      tree.checkOpen();
      await tree.refresh(force: force, initial: initial);
    } finally {
      _running--;
      if (_queue.isNotEmpty) _queue.removeAt(0).complete();
    }
  }

  /// [path] is relative to the share, and may name the changed item or
  /// the selected root. Wake overlapping observers even if FUSE lost events.
  void invalidate(Share share, String path) {
    for (final tree in _trees.values) {
      if (tree.share != share) continue;
      final root = tree.path;
      if (root == path || path.isEmpty || root.startsWith('$path/')) {
        tree._verify = true;
      } else if (root.isEmpty || path.startsWith('$root/')) {
        tree.relist = true;
        tree.mark(root.isEmpty ? path : path.substring(root.length + 1));
      }
    }
  }

  void clear() {
    for (final tree in _trees.values) {
      tree.close();
    }
    _trees.clear();
  }
}

typedef _Node = ({FileStat stat, String hash});

bool _same(FileStat a, FileStat b) =>
    a.type == b.type &&
    a.size == b.size &&
    a.modified == b.modified &&
    a.changed == b.changed;
bool _internal(String name) => name.toLowerCase().startsWith('.syncdesk-');
const _changed = FormatException('同步目录中的文件正在变化，请稍后重试');

class _Tree {
  _Tree(this.share, this.path, this.digest);
  final Share share;
  final String path;
  final Future<String> Function(String) digest;
  final _prefix = '${randomKey()}:';
  final _journal = <int, Set<String>>{};
  final _watchers = <String, StreamSubscription<FileSystemEvent>>{};
  final _age = Stopwatch();
  final _watchBackoff = Stopwatch();
  int _revision = 0, _retained = 0;
  String? _root;
  DateTime? _mtime;
  Timer? idle;
  Future<void>? reading;
  Map<String, _Node> _nodes = {};
  Set<String> _writes = {};
  bool closed = false, relist = true, _verify = false;

  void checkOpen() {
    if (closed) throw const FormatException('同步目录已关闭');
  }

  void close() {
    closed = true;
    idle?.cancel();
    for (final watcher in _watchers.values) {
      unawaited(watcher.cancel().catchError((Object _) {}));
    }
    _watchers.clear();
  }

  void mark(String key) {
    if (_writes.length >= 1024) {
      _verify = true;
      return;
    }
    _writes.add(key);
    if (_nodes[key]?.stat.type != FileSystemEntityType.file) relist = true;
  }

  void _listen(Directory dir) {
    if (!FileSystemEntity.isWatchSupported ||
        _watchers.containsKey(dir.path) ||
        _watchers.length >= 32 ||
        _watchBackoff.isRunning && _watchBackoff.elapsed.inSeconds < 10 ||
        Platform.isWindows && dir.path != _root) {
      return;
    }
    void lost() {
      _watchers.remove(dir.path);
      relist = true;
      _watchBackoff
        ..reset()
        ..start();
    }

    void changed(String absolute, bool structural) {
      if (!p.isWithin(_root!, absolute)) {
        relist = true;
        return;
      }
      final parts = p.split(p.relative(absolute, from: _root));
      if (parts.any(_internal)) return;
      if (structural) relist = true;
      mark(parts.join('/'));
    }

    try {
      _watchers[dir.path] = dir
          .watch(recursive: Platform.isWindows)
          .listen(
            (event) {
              if (closed) return;
              if (event is FileSystemModifyEvent && !event.contentChanged) {
                return;
              }
              if (event is FileSystemModifyEvent && event.isDirectory) {
                relist = true;
                return;
              }
              changed(
                event.path,
                event is! FileSystemModifyEvent || event.isDirectory,
              );
              if (event is FileSystemMoveEvent && event.destination != null) {
                changed(event.destination!, true);
              }
            },
            onDone: lost,
            onError: (Object _) => lost(),
            cancelOnError: true,
          );
    } on FileSystemException {
      // Fall back to scheduled reconciliation.
    } on UnsupportedError {
      // Some external storage providers have no watch support.
    }
  }

  String _relative(String key) => path.isEmpty ? key : '$path/$key';
  Future<String> _resolveRoot() async {
    if (await FileSystemEntity.isLink(share.root.path)) {
      throw const FormatException('不能同步链接目录');
    }
    final root = await share.resolve(path, allowRoot: true);
    if (_root != null && !p.equals(_root!, root) ||
        await FileSystemEntity.type(root, followLinks: false) !=
            FileSystemEntityType.directory) {
      throw const FormatException('同步目录已移动、删除或无法访问');
    }
    if (Platform.isWindows) {
      var dir = root;
      checkSyncEntry(dir);
      if (path.isNotEmpty) {
        for (final _ in path.split('/')) {
          dir = p.dirname(dir);
          checkSyncEntry(dir);
        }
      }
    }
    checkOpen();
    return root;
  }

  Future<_Node> _readFile(String key, FileStat stat, bool verify) async {
    final old = _nodes[key];
    if (!verify && old != null && _same(old.stat, stat)) return old;
    final absolute = await share.resolve(_relative(key));
    checkSyncEntry(absolute);
    if (stat.type != FileSystemEntityType.file ||
        !p.equals(absolute, await File(absolute).resolveSymbolicLinks())) {
      throw const FormatException('同步目录包含链接或不支持的文件类型');
    }
    checkOpen();
    final hash = await digest(absolute);
    if (!_same(stat, await FileStat.stat(absolute)) ||
        await share.resolve(_relative(key)) != absolute) {
      throw _changed;
    }
    return (stat: stat, hash: hash);
  }

  Future<void> refresh({required bool force, required bool initial}) async {
    final root = _root = await _resolveRoot();
    final stat = await FileStat.stat(root);
    if (stat.type != FileSystemEntityType.directory) throw _changed;
    final interval = _watchers.isEmpty ? 3 : (Platform.isWindows ? 30 : 6);
    final verify = force || _verify;
    final all =
        verify ||
        initial ||
        relist ||
        stat.modified != _mtime ||
        _age.elapsed.inSeconds >= interval;
    if (!all && _writes.isEmpty) return;
    final writes = _writes;
    _writes = {};
    _verify = relist = false;
    final next = all ? <String, _Node>{} : {..._nodes};
    if (all) {
      final folders = <String>{};
      final names = <String>{};
      Future<void> walk(
        Directory dir,
        String parent,
        int depth,
        bool rehash,
      ) async {
        checkOpen();
        folders.add(dir.path);
        _listen(dir);
        await for (final item in dir.list(followLinks: false)) {
          checkOpen();
          final name = p.basename(item.path);
          if (_internal(name)) continue;
          if (depth >= 60) throw const FormatException('同步文件夹超过 60 层');
          final key = joinPath(parent, name);
          if (!names.add(key.toLowerCase())) {
            throw const FormatException('同步目录有仅大小写不同的同名项');
          }
          if (names.length > 10000) {
            throw const FormatException('每个同步目录最多包含 10000 项');
          }
          if (item is Link) throw const FormatException('同步目录包含链接');
          checkSyncEntry(item.path);
          final info = await item.stat();
          final read = rehash || writes.contains(key);
          if (item is Directory) {
            if (info.type != FileSystemEntityType.directory ||
                !p.equals(item.path, await share.resolve(_relative(key))) ||
                !p.equals(item.path, await item.resolveSymbolicLinks())) {
              throw _changed;
            }
            next[key] = (stat: info, hash: '');
            await walk(item, key, depth + 1, read);
          } else {
            next[key] = await _readFile(key, info, read);
          }
        }
      }

      await walk(Directory(root), '', 0, verify);
      for (final folder in _watchers.keys.toList()) {
        if (!folders.contains(folder)) await _watchers.remove(folder)?.cancel();
      }
      _age
        ..reset()
        ..start();
    } else {
      // A content-only event requires no enumeration of sibling files.
      for (final key in writes) {
        final absolute = await share.resolve(_relative(key));
        next[key] = await _readFile(key, await FileStat.stat(absolute), true);
      }
    }
    await _resolveRoot();
    _mtime = stat.modified;
    final changed = <String>{};
    for (final key in all ? {..._nodes.keys, ...next.keys} : writes) {
      final a = _nodes[key], b = next[key];
      if (a == null ||
          b == null ||
          a.hash != b.hash ||
          a.stat.modified != b.stat.modified ||
          a.stat.size != b.stat.size) {
        changed.add(key);
      }
    }
    _nodes = next;
    if (changed.isEmpty) return;
    _journal[++_revision] = changed;
    _retained += changed.length;
    while (_journal.length > 64 || _retained > 10000) {
      _retained -= _journal.remove(_journal.keys.first)!.length;
    }
  }

  Json response(String? cursor) {
    final since =
        cursor != null && cursor.length <= 100 && cursor.startsWith(_prefix)
        ? int.tryParse(cursor.substring(_prefix.length))
        : null;
    final next = '$_prefix$_revision';
    Json entry(String key) {
      final item = _nodes[key]!;
      return {
        'path': key,
        'dir': item.hash.isEmpty,
        'time': item.stat.modified.millisecondsSinceEpoch,
        'size': item.hash.isEmpty ? 0 : item.stat.size,
        'hash': item.hash,
      };
    }

    if (since == null ||
        since > _revision ||
        since < _revision - _journal.length) {
      return {'cursor': next, 'entries': _nodes.keys.map(entry).toList()};
    }
    final delta = <String>{
      for (final batch in _journal.entries)
        if (batch.key > since) ...batch.value,
    };
    return {
      'cursor': next,
      'upserts': delta.where(_nodes.containsKey).map(entry).toList(),
      'removed': delta.where((key) => !_nodes.containsKey(key)).toList(),
    };
  }
}
