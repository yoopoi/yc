import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// Videos bypass this entirely. The native player makes its own range requests.
Future<Uint8List> readMedia(
  http.Client client,
  String url, {
  required int maxBytes,
  void Function(double)? onProgress,
  void Function(Uint8List)? onFirstScan,
}) async {
  const timeout = Duration(seconds: 15);
  final request = http.Request('GET', Uri.parse(url))..followRedirects = false;
  final response = await client.send(request).timeout(timeout);
  if (response.statusCode != 200) throw const FormatException('无法读取文件');
  final size = response.contentLength;
  if (size != null && size > maxBytes) {
    throw const FormatException('文件超出预览大小限制');
  }
  final bytes = size == null ? null : Uint8List(size);
  final chunks = BytesBuilder(copy: false);
  var received = 0;
  var nextScan = 16384;
  var lastProgress = 0.0;
  await for (final chunk in response.stream.timeout(timeout)) {
    final end = received + chunk.length;
    if (end > (size ?? maxBytes)) {
      throw const FormatException('文件超出预览大小限制');
    }
    if (bytes == null) {
      chunks.add(chunk);
    } else {
      bytes.setRange(received, end, chunk);
      final progress = end / bytes.length;
      if (progress - lastProgress >= 0.02) {
        onProgress?.call(progress);
        lastProgress = progress;
      }
      if (onFirstScan != null && end >= nextScan && end < bytes.length) {
        // Stop scanning after 2 MiB. Geometric intervals bound the total work.
        const limit = 2 * 1024 * 1024;
        final preview = jpegPreview(
          Uint8List.sublistView(bytes, 0, end.clamp(0, limit)),
        );
        if (preview != null) onFirstScan(preview);
        if (preview != null || end >= limit) onFirstScan = null;
        nextScan = end * 2;
      }
    }
    received = end;
  }
  if (received == 0 || (size != null && size != received)) {
    throw const FormatException('文件传输不完整');
  }
  return bytes ?? chunks.takeBytes();
}

/// Terminate a progressive JPEG at the first completed scan. Skip metadata by
/// marker length so an EXIF thumbnail cannot be mistaken for the main image.
Uint8List? jpegPreview(Uint8List data) {
  if (data.length < 4 || data[0] != 255 || data[1] != 0xd8) return null;
  int i = 2;
  bool progressive = false;
  while (i + 3 < data.length && data[i] == 255) {
    final marker = data[i + 1];
    if (marker == 255) {
      i++;
      continue;
    }
    if (marker == 0xc2) progressive = true;
    final length = (data[i + 2] << 8) + data[i + 3];
    if (length < 2) return null;
    i += length + 2;
    if (marker != 0xda) continue;
    if (!progressive) return null;
    for (; i + 1 < data.length; i++) {
      if (data[i] != 255) continue;
      final next = data[i + 1];
      if (next == 0 || next == 255 || (next >= 0xd0 && next <= 0xd7)) continue;
      if (next == 0xd9) return null;
      return data.sublist(0, i + 2)..[i + 1] = 0xd9;
    }
  }
  return null;
}

/// Keep vector previews local. Do not allow a peer to make the viewer fetch
/// remote images, interpret scripts or expand a chain of XML entities.
String safeSvg(Uint8List bytes) {
  final source = utf8.decode(bytes);
  if (RegExp(
    r'''<!ENTITY|<(?:[\w.-]+:)?(?:image|script|foreignObject)\b|href\s*=\s*["'](?!#)''',
    caseSensitive: false,
  ).hasMatch(source)) {
    throw const FormatException('此 SVG 含有外部资源或不支持的内容');
  }
  return source;
}
