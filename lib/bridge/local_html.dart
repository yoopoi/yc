import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

/// Only an internal viewer ticket may supply the document bytes. Neither a
/// local path nor a network URL from the message is passed to the WebView.
Future<void> openHtmlDocument(
  String url, {
  required bool dark,
  required bool eink,
}) async {
  final uri = Uri.tryParse(url);
  if (!Platform.isAndroid ||
      uri == null ||
      uri.scheme != 'http' ||
      !const {'127.0.0.1', '::1', 'localhost'}.contains(uri.host) ||
      uri.userInfo.isNotEmpty) {
    throw const FormatException('网页预览地址无效');
  }
  final cache = await const MethodChannel(
    'syncdesk/native',
  ).invokeMethod<String>('viewerCache');
  if (cache == null || !p.isAbsolute(cache)) {
    throw const FormatException('无法创建网页预览');
  }
  final root = await Directory(
    p.join(cache, 'hardhtml'),
  ).create(recursive: true);
  final directory = await root.createTemp('doc-');
  final file = File(p.join(directory.path, 'index.html'));
  const max = 64 * 1024 * 1024;
  const timeout = Duration(seconds: 18);
  final client = HttpClient()
    ..connectionTimeout = timeout
    ..findProxy = ((_) => 'DIRECT');
  try {
    final request = await client.getUrl(uri);
    request.followRedirects = false;
    final response = await request.close().timeout(timeout);
    if (response.statusCode != 200) throw const FormatException('无法读取 HTML 文件');
    const limit = FormatException('HTML 超过 64 MiB 的预览上限');
    if (response.contentLength > max) throw limit;
    int read = 0;
    final sink = file.openWrite();
    try {
      await sink.addStream(
        response.timeout(timeout).map((chunk) {
          read += chunk.length;
          if (read > max) throw limit;
          return chunk;
        }),
      );
    } finally {
      await sink.close();
    }
    if (read == 0 ||
        response.contentLength >= 0 && read != response.contentLength) {
      throw const FormatException('HTML 文件为空或不完整');
    }
    client.close();
    await const MethodChannel('syncdesk/native').invokeMethod<bool>(
      'openHtmlFile',
      {'path': file.path, 'dark': dark, 'eink': eink},
    );
  } finally {
    client.close(force: true);
    try {
      await directory.delete(recursive: true);
    } on FileSystemException {
      /* OS cache cleanup */
    }
  }
}
