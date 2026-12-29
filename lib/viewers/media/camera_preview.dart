import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../../bridge/windows_photo.dart';
import '../../photo_formats.dart';
import 'raw_preview.dart';

const _maxFileBytes = 256 * 1024 * 1024;
const _idle = Duration(seconds: 20);
const _channel = MethodChannel('syncdesk/native');

Future<Uint8List?> _platformPreview(File file, int side) async {
  if (Platform.isWindows) return windowsPhotoPreview(file, side);
  if (Platform.isAndroid) {
    return _channel.invokeMethod<Uint8List>('photoPreview', {
      'path': file.path,
      'side': side,
    });
  }
  return null;
}

/// Stage the scoped stream in a unique private directory. RAW containers can
/// require random access, and the original must not cross a method channel.
Future<({Uint8List bytes, bool embedded})> cameraPreview(
  http.Client client,
  String url,
  String extension, {
  void Function(double)? onProgress,
  bool Function()? cancelled,
  Future<Uint8List?> Function(File, int) decode = _platformPreview,
}) async {
  if (!cameraExtensions.contains(extension)) {
    throw const FormatException('图片格式无效');
  }
  void check() {
    if (cancelled?.call() == true) throw const FormatException('已关闭预览');
  }

  final android = Platform.isAndroid;
  final cache = android
      ? await _channel.invokeMethod<String>('viewerCache')
      : null;
  if (android && (cache == null || !p.isAbsolute(cache))) {
    throw const FormatException('无法创建图片预览');
  }
  final base = android
      ? await Directory(p.join(cache!, 'hardphoto')).create(recursive: true)
      : Directory.systemTemp;
  check();
  final folder = await base.createTemp(android ? 'view-' : 'hardphoto-');
  try {
    final file = File(p.join(folder.path, 'original.$extension'));
    final response = await client
        .send(http.Request('GET', Uri.parse(url))..followRedirects = false)
        .timeout(_idle);
    if (response.statusCode != 200) throw const FormatException('无法读取图片');
    final length = response.contentLength;
    const large = FormatException('图片超过 256 MiB 的预览上限，原文件仍可正常传输');
    if (length != null && length > _maxFileBytes) throw large;
    int received = 0;
    double progress = 0;
    Stream<List<int>> checked() async* {
      await for (final part in response.stream.timeout(_idle)) {
        check();
        received += part.length;
        if (received > _maxFileBytes) throw large;
        if (length != null && received > length) {
          throw const FormatException('图片长度不符');
        }
        if (length != null &&
            length > 0 &&
            received / length - progress >= 0.02) {
          progress = received / length;
          onProgress?.call(progress);
        }
        yield part;
      }
    }

    final sink = file.openWrite();
    try {
      await sink.addStream(checked());
    } finally {
      await sink.close();
    }
    if (received == 0 || length != null && received != length) {
      throw const FormatException('图片传输不完整');
    }
    check();
    onProgress?.call(1);
    Uint8List? raster;
    try {
      raster = await decode(file, 3200);
    } on Exception {
      // Some cameras use proprietary codecs but include a developed JPEG.
    }
    check();
    if (raster != null && raster.isNotEmpty) {
      return (bytes: raster, embedded: false);
    }
    if (rawExtensions.contains(extension)) {
      final jpeg = await embeddedRawPreview(file);
      if (jpeg != null) return (bytes: jpeg, embedded: true);
      throw const FormatException('此 RAW 未找到可用的内嵌预览，系统也无法解码该相机格式');
    }
    // Some Flutter engines support HEIF even when the platform bridge is
    // unavailable. Small originals can still use the engine's own codec.
    if (received <= 48 * 1024 * 1024) {
      return (bytes: await file.readAsBytes(), embedded: false);
    }
    throw const FormatException('此设备暂不支持这张 HEIF 图片的编码');
  } on FileSystemException {
    throw const FormatException('无法缓存图片，请检查设备剩余空间');
  } finally {
    try {
      await folder.delete(recursive: true);
    } on FileSystemException {
      // System cache cleanup can race a cancelled decode.
    }
  }
}
