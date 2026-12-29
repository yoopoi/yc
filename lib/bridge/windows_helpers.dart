import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../engine/storage.dart';
import '../photo_formats.dart';
import '../viewers/media/raw_preview.dart';

/// The same isolated .NET readers as the desktop application. Paths are sent
/// over stdin, never interpolated into shell commands or command-line options.
final class WindowsHelpers {
  WindowsHelpers(this._profile, {Directory? binaries})
    : _bin =
          binaries?.path ??
          p.join(p.dirname(Platform.resolvedExecutable), 'bin');

  final Directory _profile;
  final String _bin;
  bool _clipboardBusy = false;
  _Reader? _active;
  final _thumbnails = <_Reader>{};

  Future<dynamic> clipboard(Json? payload) => _clipboard(payload);

  // The local paste command returns binary PNG over the pipe. Keep the smaller
  // JSON/base64 limits for network clipboard requests completely separate.
  Future<Uint8List> chatImage(int sequence) async =>
      await _clipboard(null, imageSequence: sequence) as Uint8List;

  Future<dynamic> _clipboard(Json? payload, {int? imageSequence}) async {
    if (_clipboardBusy) throw const FormatException('剪贴板正在使用，请稍后重试');
    final maximum = (imageSequence == null ? 18 : 68) * 1024 * 1024;
    final data = payload == null ? null : utf8.encode(jsonEncode(payload));
    if (data != null && data.length > maximum) {
      throw const FormatException('剪贴板内容过大，请直接发送文件');
    }
    _clipboardBusy = true;
    Process? child;
    try {
      final process = child = await Process.start(
        p.join(_bin, 'clipboard.exe'),
        imageSequence != null
            ? ['chat-image', imageSequence.toString()]
            : data == null
            ? ['read']
            : ['write', _profile.path],
      );
      unawaited(process.stderr.drain<void>());
      Future<dynamic> exchange() async {
        if (data != null) process.stdin.add(data);
        await process.stdin.close();
        final buffer = BytesBuilder(copy: false);
        await for (final chunk in process.stdout) {
          if (buffer.length + chunk.length > maximum) {
            throw const FormatException('剪贴板内容过大，请直接发送文件');
          }
          buffer.add(chunk);
        }
        final code = await process.exitCode;
        if (imageSequence != null) {
          if (code == 2) throw const FormatException('图片过大，请使用文件发送');
          if (code == 3) throw const FormatException('剪贴板刚刚改变，请重试');
          if (code != 0 || buffer.isEmpty) {
            throw const FormatException('读取图片失败，请重新复制');
          }
          return buffer.takeBytes();
        }
        if (code != 0) throw const FormatException();
        return jsonDecode(utf8.decode(buffer.takeBytes()));
      }

      final reply = await exchange().timeout(const Duration(seconds: 20));
      if (reply is Map && reply['error'] is String) {
        throw FormatException(reply['error']);
      }
      return reply;
    } on FormatException catch (error) {
      if (error.message.isNotEmpty) rethrow;
      throw const FormatException('无法处理剪贴板内容');
    } catch (_) {
      throw const FormatException('无法访问 Windows 剪贴板，请重试');
    } finally {
      child?.kill();
      _clipboardBusy = false;
    }
  }

  Future<String?> thumbnail(String path, int size) async {
    final String? image = (await thumbnailInfo(path, size))?['data'];
    final ext = p.extension(path).toLowerCase();
    if (image != null ||
        size <= 0 ||
        ext.length < 2 ||
        !rawExtensions.contains(ext.substring(1))) {
      return image;
    }
    // Some RAW containers have a usable camera JPEG but no installed codec.
    // Only stage that bounded JPEG, never a second copy of the RAW file.
    try {
      final source = await DropSource(path).describe();
      if (source['dir'] == true || source['size'] > 256 << 20) return null;
      final jpeg = await embeddedRawPreview(File(path));
      if (jpeg == null) return null;
      final folder = await Directory.systemTemp.createTemp('hardphoto-');
      final preview = File(p.join(folder.path, 'preview.jpg'));
      try {
        await preview.create(exclusive: true);
        await preview.writeAsBytes(jpeg);
        return (await thumbnailInfo(preview.path, size))?['data'];
      } finally {
        if (await preview.exists()) await preview.delete();
        await folder.delete();
      }
    } on Exception {
      return null;
    }
  }

  Future<Json?> thumbnailInfo(String path, int size) async {
    final kind = switch (p.extension(path).toLowerCase()) {
      '.pdf' => 'pdf',
      '.png' ||
      '.apng' ||
      '.jpg' ||
      '.jpeg' ||
      '.jfif' ||
      '.webp' ||
      '.gif' ||
      '.avif' ||
      '.heic' ||
      '.heif' ||
      '.bmp' ||
      '.tif' ||
      '.tiff' ||
      '.ico' => 'image',
      final ext
          when ext.length > 1 && cameraExtensions.contains(ext.substring(1)) =>
        'image',
      '.mp4' ||
      '.m4v' ||
      '.mov' ||
      '.mkv' ||
      '.webm' ||
      '.avi' ||
      '.3gp' ||
      '.3gpp' ||
      '.wmv' ||
      '.mpeg' ||
      '.mpg' ||
      '.ts' ||
      '.m2ts' => 'video',
      _ => null,
    };
    if (kind == null || size < 1) return null;
    try {
      if ((await DropSource(path).describe())['dir'] == true) return null;
      // Desk bounds concurrent decodes to two. Keep each reader warm while
      // scrolling, then release the codec's resources after an idle period.
      final worker =
          _thumbnails.where((r) => !r.busy).firstOrNull ??
          _Reader(p.join(_bin, 'thumbnail.exe'), '', pdf: false);
      _thumbnails.add(worker);
      worker.idle?.cancel();
      try {
        final op = kind == 'video' ? 'videoInfo' : kind;
        final line = await worker.request(
          '$op\t${min(size, 256)}\t$path',
          worker.line,
          seconds: 8,
        );
        final separator = kind == 'video' ? line.indexOf('\t') : -1;
        final image = line.substring(separator + 1);
        final duration = separator > 0
            ? int.tryParse(line.substring(0, separator))
            : null;
        return {
          if (_validPng(image)) 'data': image,
          if (duration != null && duration > 0) 'durationMs': duration,
        };
      } finally {
        void retire() {
          _thumbnails.remove(worker);
          unawaited(worker.stop());
        }

        if (worker.stopped || ++worker.uses >= 32) {
          retire();
        } else {
          worker.idle = Timer(const Duration(seconds: 10), retire);
        }
      }
    } catch (_) {
      return null;
    }
  }

  static bool _validPng(String data) =>
      data.length <= 512 * 1024 && data.startsWith('iVBORw0KGgo');

  Future<Json?> viewer(String op, Json args) async {
    final session = args['session'] as String;
    final pdf = op.startsWith('pdf');
    final current = _active;
    if (op.endsWith('Close')) {
      if (current != null && current.session == session) {
        _active = null;
        await current.stop();
      }
      return null;
    }
    if (op.endsWith('Open')) {
      final file = DropSource(args['path']);
      final ext = p.extension(file.name).toLowerCase();
      if (pdf ? ext != '.pdf' : !const {'.dxf', '.dwg'}.contains(ext)) {
        throw const FormatException('预览文件类型不匹配');
      }
      final reader = _active = _Reader(
        pdf
            ? p.join(_bin, 'thumbnail.exe')
            : p.join(_bin, 'cad', 'SyncDesk.Cad.exe'),
        session,
        pdf: pdf,
      );
      try {
        await current?.stop();
        if ((await file.describe())['dir'] == true || reader != _active) {
          throw const FormatException('预览已关闭');
        }
        return await reader.request(file.source, () async {
          if (!pdf) return Json.from(jsonDecode(await reader.line()));
          final pages = await reader.number();
          if (pages <= 0) throw const FormatException('PDF 中没有页面');
          return {'pages': pages};
        }, seconds: pdf ? 20 : 120);
      } catch (_) {
        if (_active == reader) _active = null;
        await reader.stop();
        rethrow;
      }
    }
    if (current == null || current.session != session || current.pdf != pdf) {
      throw const FormatException('预览已关闭，请重新打开');
    }
    if (!pdf) {
      final tile = await current.request(
        "${args['x']} ${args['y']} ${args['level']}",
        current.line,
        seconds: 30,
      );
      if (tile.isEmpty) return {};
      if (!_validPng(tile)) throw const FormatException('图纸分块损坏');
      return {'bytes': tile};
    }
    final target = args['width'] as int;
    return current.request("${args['page']}\t$target", () async {
      final length = await current.number();
      if (length < 24 || length > 32 * 1024 * 1024) {
        throw const FormatException('PDF 页面大小异常');
      }
      final bytes = await current.read(length);
      final header = ByteData.sublistView(bytes, 0, 24);
      final width = header.getUint32(16);
      final height = header.getUint32(20);
      if (header.getUint32(0) != 0x89504e47 ||
          width < 1 ||
          height < 1 ||
          width > target ||
          height > 4096 ||
          width * height > 8000000) {
        throw const FormatException('PDF 页面损坏');
      }
      return {'bytes': bytes, 'width': width, 'height': height};
    }, seconds: 20);
  }

  Future<void> close() async {
    await Future.wait([
      if (_active != null) _active!.stop(),
      for (final entry in _thumbnails) entry.stop(),
    ]);
    _thumbnails.clear();
    _active = null;
  }
}

/// Serialize requests on a single document. Closing a stale session never
/// kills the next viewer or associates its reply with a different request.
final class _Reader {
  _Reader(this._exe, this.session, {required this.pdf});
  final String _exe;
  final String session;
  final bool pdf;
  Future<void> _tail = Future.value();
  Process? _process;
  Future<int>? _exit;
  StreamIterator<List<int>>? _chunks;
  StreamIterator<String>? _lines;
  List<int> _chunk = const [];
  int _offset = 0;
  int uses = 0;
  bool busy = false;
  bool stopped = false;
  Timer? idle;

  Future<Process> _launch() async {
    final process = await Process.start(_exe, [if (pdf) '--pdf']);
    _process = process;
    unawaited(process.stderr.drain<void>());
    if (pdf) {
      _chunks = StreamIterator(process.stdout);
    } else {
      _lines = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
    }
    if (stopped) {
      process.kill();
      throw const FormatException('预览已关闭');
    }
    return process;
  }

  Future<int> stop() {
    idle?.cancel();
    stopped = true;
    final process = _process;
    if (process == null) return Future.value(-1);
    return _exit ??= _end(process);
  }

  Future<int> _end(Process process) async {
    process.kill();
    await _lines?.cancel();
    await _chunks?.cancel();
    return process.exitCode.timeout(
      const Duration(seconds: 3),
      onTimeout: () => -1,
    );
  }

  Future<T> request<T>(
    String message,
    Future<T> Function() receive, {
    required int seconds,
  }) {
    busy = true;
    final result = _tail.then((_) async {
      if (stopped) throw const FormatException('预览已关闭');
      try {
        final child = _process ?? await _launch();
        child.stdin.add(utf8.encode('$message\n'));
        await child.stdin.flush();
        return await receive().timeout(Duration(seconds: seconds));
      } catch (_) {
        final code = await stop();
        if (pdf) {
          throw FormatException(
            code == 2 ? 'PDF 已加密，请先解除密码保护' : '无法读取 PDF，请重新打开',
          );
        }
        if (code == 2) throw const FormatException('暂不支持此版本的 CAD 图纸');
        if (code == 3) throw const FormatException('内存不足，无法预览此图纸');
        throw const FormatException('无法读取图纸，请检查文件是否完整');
      } finally {
        busy = false;
      }
    });
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<String> line() async {
    if (!await _lines!.moveNext()) throw const FormatException();
    return _lines!.current;
  }

  Future<int> number() async =>
      ByteData.sublistView(await read(4)).getUint32(0, Endian.little);

  // WinRT's PDF renderer prefixes each PNG with its length. A pipe read can
  // split either field, or carry the length and image bytes in a single read.
  Future<Uint8List> read(int length) async {
    final result = Uint8List(length);
    int written = 0;
    while (written < length) {
      if (_offset == _chunk.length) {
        if (!await _chunks!.moveNext()) throw const FormatException();
        _chunk = _chunks!.current;
        _offset = 0;
      }
      final count = min(length - written, _chunk.length - _offset);
      result.setRange(written, written + count, _chunk, _offset);
      written += count;
      _offset += count;
    }
    return result;
  }
}
