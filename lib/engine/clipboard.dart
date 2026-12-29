part of 'desk.dart';

// Independent of the workspace's file copy/cut marker. The only network
// operation is a read. Only the local UI can request a system clipboard write.
const _clipboardProtocol = 1;
const _clipboardTextLimit = 512 * 1024;
const _clipboardBinaryLimit = 12 * 1024 * 1024;
const _clipboardWireLimit = _clipboardBinaryLimit ~/ 3 * 4 + 64 * 1024;
const _invalidClipboard = FormatException('剪贴板内容无效或格式不支持');

// Rebuild a small, portable payload. Never pass paths, clipboard commands,
// shell options or additional native metadata through to the other device.
Json _clipboardPayload(dynamic input) {
  if (input is! Map) throw _invalidClipboard;
  var remaining = _clipboardBinaryLimit;
  String binary(dynamic value, {bool image = false}) {
    if (value is! String ||
        value.length % 4 != 0 ||
        value.length > ((remaining + 2) ~/ 3) * 4 ||
        RegExp(r'[^a-zA-Z0-9+/=]').hasMatch(value)) {
      throw _invalidClipboard;
    }
    final padding = value.endsWith('==')
        ? 2
        : value.endsWith('=')
        ? 1
        : 0;
    final end = value.indexOf('=');
    if (end >= 0 && end != value.length - padding) throw _invalidClipboard;
    remaining -= value.length ~/ 4 * 3 - padding;
    if (remaining < 0) throw _invalidClipboard;
    if (image) {
      if (value.length < 36) throw _invalidClipboard;
      final bytes = base64Decode(value.substring(0, 32));
      final header = ByteData.sublistView(bytes);
      final w = header.getUint32(16), h = header.getUint32(20);
      if (header.getUint32(0) != 0x89504e47 ||
          header.getUint32(4) != 0x0d0a1a0a ||
          header.getUint32(8) != 13 ||
          header.getUint32(12) != 0x49484452 ||
          w < 1 ||
          h < 1 ||
          w > 8192 ||
          h > 8192 ||
          w * h > 16777216) {
        throw _invalidClipboard;
      }
    }
    return value;
  }

  switch (input['kind']) {
    case 'text':
      final text = input['text'];
      if (text is! String || text.isEmpty || text.contains('\x00')) {
        throw _invalidClipboard;
      }
      if (text.length > _clipboardTextLimit ||
          utf8.encode(text).length > _clipboardTextLimit) {
        throw const FormatException('剪贴板文字超过 512 KiB，请改用文件传输');
      }
      return {'kind': 'text', 'text': text};
    case 'image':
      return {'kind': 'image', 'data': binary(input['data'], image: true)};
    case 'files':
      final items = input['files'];
      if (items is! List || items.isEmpty || items.length > 16) {
        throw _invalidClipboard;
      }
      final names = <String>{};
      final files = <Json>[];
      for (final item in items) {
        if (item is! Map || item['name'] is! String) throw _invalidClipboard;
        final name = checkedName(item['name']);
        if (!names.add(name.toLowerCase())) {
          throw const FormatException('剪贴板包含同名文件，请分开复制');
        }
        files.add({'name': name, 'data': binary(item['data'])});
      }
      return {'kind': 'files', 'files': files};
    default:
      throw _invalidClipboard;
  }
}

// Keep large PNG and file payloads off the Flutter UI isolate. The web
// renderer only ever receives a type and a count, not the clipboard itself.
Future<Uint8List> _encodeClipboard(dynamic value) async {
  Uint8List encode() => utf8.encode(jsonEncode(_clipboardPayload(value)));
  if (value is Map &&
      value['text'] is String &&
      value['text'].length < 16384 &&
      value['kind'] == 'text') {
    return encode();
  }
  return Isolate.run(encode);
}

Future<Json> _decodeClipboard(Uint8List bytes) async {
  Json decode() {
    dynamic raw;
    try {
      raw = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw _invalidClipboard;
    }
    return _clipboardPayload(raw);
  }

  if (bytes.length < 16384) return decode();
  return Isolate.run(decode);
}

const _badImage = FormatException('请粘贴一张完整的 PNG、JPEG、GIF、WebP 或 BMP 图片');

// Check the actual container, declared dimensions and matching extension on
// both sides of the preview. Never use the clipboard filename as a path.
(int, int) _pasteDimensions(Uint8List bytes, String extension) {
  final data = ByteData.sublistView(bytes);
  final n = bytes.length;
  int le16(int offset) => data.getUint16(offset, Endian.little);
  int le32(int offset) => data.getUint32(offset, Endian.little);
  int le24(int offset) => le16(offset) | (bytes[offset + 2] << 16);
  if (n < 14) throw _badImage;
  switch (extension) {
    case '.png':
    case '.apng':
      if (n < 58 ||
          data.getUint32(0) != 0x89504e47 ||
          data.getUint32(4) != 0x0d0a1a0a ||
          data.getUint32(8) != 13 ||
          data.getUint32(12) != 0x49484452 ||
          data.getUint32(n - 12) != 0 ||
          data.getUint32(n - 8) != 0x49454e44 ||
          data.getUint32(n - 4) != 0xae426082) {
        throw _badImage;
      }
      var offset = 33, payload = false, chunks = 0;
      while (offset + 12 <= n - 12) {
        if (++chunks > 16384) throw _badImage;
        final length = data.getUint32(offset);
        final chunk = data.getUint32(offset + 4);
        if (chunk == 0x49444154 && length > 0) payload = true;
        if (chunk == 0x49484452 || chunk == 0x49454e44) throw _badImage;
        offset += 12 + length;
      }
      if (!payload || offset != n - 12) throw _badImage;
      return (data.getUint32(16), data.getUint32(20));
    case '.jpg':
    case '.jpeg':
    case '.jfif':
      if (data.getUint16(0) != 0xffd8 || data.getUint16(n - 2) != 0xffd9) {
        throw _badImage;
      }
      var i = 2;
      (int, int)? size;
      while (i + 4 < n && bytes[i] == 0xff) {
        while (i < n && bytes[i] == 0xff) {
          i++;
        }
        if (i + 3 >= n) break;
        final marker = bytes[i++];
        final length = data.getUint16(i);
        if (length < 2 || i + length > n - 2) break;
        if (marker == 0xda && size != null && i + length < n - 2) return size;
        if (marker >= 0xc0 && marker <= 0xc3 && length >= 8) {
          size = (data.getUint16(i + 5), data.getUint16(i + 3));
        }
        i += length;
      }
      throw _badImage;
    case '.gif':
      if (n < 26 ||
          data.getUint32(0) != 0x47494638 ||
          !const {0x3761, 0x3961}.contains(data.getUint16(4)) ||
          bytes.last != 0x3b) {
        throw _badImage;
      }
      return (le16(6), le16(8));
    case '.bmp':
      if (n < 54 ||
          data.getUint16(0) != 0x424d ||
          le32(2) != n ||
          le32(14) < 40 ||
          14 + le32(14) > le32(10) ||
          le32(10) >= n ||
          le16(26) != 1) {
        throw _badImage;
      }
      return (le32(18), data.getInt32(22, Endian.little).abs());
    case '.webp':
      if (n < 26 ||
          data.getUint32(0) != 0x52494646 ||
          data.getUint32(8) != 0x57454250 ||
          le32(4) + 8 != n ||
          le32(16) + 20 > n) {
        throw _badImage;
      }
      return switch (data.getUint32(12)) {
        0x56503858 when n > 30 && le32(16) == 10 => (
          le24(24) + 1,
          le24(27) + 1,
        ),
        0x5650384c when bytes[20] == 0x2f => (
          (le32(21) & 0x3fff) + 1,
          ((le32(21) >> 14) & 0x3fff) + 1,
        ),
        0x56503820 when n >= 30 && le24(23) == 0x2a019d => (
          le16(26) & 0x3fff,
          le16(28) & 0x3fff,
        ),
        _ => throw _badImage,
      };
    default:
      throw _badImage;
  }
}

void _checkPasteImage(String name, Uint8List bytes) {
  if (bytes.length > _clipboardBinaryLimit) {
    throw const FormatException('图片超过 12 MiB，请使用附件发送');
  }
  checkedName(name);
  if (utf8.encode(name).length > 245) throw _badImage;
  final (w, h) = _pasteDimensions(bytes, p.extension(name).toLowerCase());
  if (w < 1 || h < 1 || w > 8192 || h > 8192 || w * h > 16777216) {
    throw const FormatException('图片尺寸过大或无效，请使用附件发送');
  }
}

Json _pastePayload(dynamic value) {
  final payload = _clipboardPayload(value);
  if (payload['kind'] == 'text') return {'text': payload['text']};
  final files = payload['files'] as List?;
  if (files != null && files.length != 1) {
    throw const FormatException('一次只能粘贴一张图片，请改用附件发送多个文件');
  }
  final image = files?.single ?? payload;
  final String name = image['name'] ?? '剪贴板图片-$now.png';
  final bytes = base64Decode(image['data']);
  _checkPasteImage(name, bytes);
  return {'name': name, 'bytes': bytes};
}

extension _SystemClipboard on Desk {
  Future<Json> _chatPasteRead(Json args) async {
    if (args.isNotEmpty || _stopping) throw _invalidClipboard;
    if (_readingClipboard) throw const FormatException('正在读取剪贴板，请稍后重试');
    _readingClipboard = true;
    try {
      final value = await native('clipboardRead', {});
      if (value is Map && value['kind'] == 'text') return _pastePayload(value);
      return await Isolate.run(() => _pastePayload(value));
    } finally {
      _readingClipboard = false;
    }
  }

  Future<Json> _chatPasteSend(Json args) async {
    final peer = args['device'], name = args['name'], bytes = args['bytes'];
    if (_stopping || _chats == null || !validId(peer) || !_canChatWith(peer)) {
      throw const FormatException('请选择本机或已配对的设备');
    }
    if (args.length != 3 || name is! String || bytes is! Uint8List) {
      throw _badImage;
    }
    _checkPasteImage(name, bytes);
    // Snapshot before the first await. Neither a later system clipboard change
    // nor a mutated UI buffer may change the picture the user confirmed.
    final snapshot = Uint8List.fromList(bytes);
    final batch = randomKey();
    late String token;
    await _duringTransfer(() async {
      await Directory(await _chatFiles.resolve('Import')).create();
      final dir = await Directory(
        await _chatFiles.resolve('Import/$batch'),
      ).create();
      final staging = Share(dir);
      final file = File(await staging.resolve(name));
      try {
        await staging.write(name, Stream.value(snapshot), snapshot.length);
        if (_stopping || !_canChatWith(peer)) {
          throw const FormatException('会话已改变');
        }
        final item = {
          'name': name,
          'path': name,
          'size': snapshot.length,
          'dir': false,
          'time': (await file.lastModified()).millisecondsSinceEpoch,
        };
        token = await _sendAttachment(peer, batch, item, staging: staging);
      } finally {
        if (await file.exists()) await file.delete();
        if (await dir.list(followLinks: false).isEmpty) await dir.delete();
      }
    });
    return {'id': token, 'count': 1};
  }

  Future<void> _serveClipboard(HttpRequest q, String key) async {
    final grant = trusted[key];
    final endpoint = server;
    void checkAccess() {
      if (grant == null ||
          !identical(grant, trusted[key]) ||
          !active ||
          _stopping ||
          endpoint == null ||
          endpoint != server) {
        throw const FormatException('连接已变更，请重新获取');
      }
      if (grant['clipboardAllowed'] == false) {
        throw const FormatException('对方已关闭这台设备的剪贴板访问权限');
      }
    }

    checkAccess();
    if (q.method != 'POST' || q.uri.hasQuery) {
      throw const FormatException('请求无效');
    }
    final args = await body(q, limit: 128);
    if (args.length != 1 || args['version'] != _clipboardProtocol) {
      throw const FormatException('请更新两端的 硬传 后重试');
    }
    checkAccess();
    if (_readingClipboard) throw const FormatException('正在读取剪贴板，请稍后重试');
    _readingClipboard = true;
    try {
      final value = await native('clipboardRead', {});
      checkAccess();
      final bytes = await _encodeClipboard(value);
      checkAccess();
      q.response.headers
        ..contentType = ContentType.json
        ..set(HttpHeaders.cacheControlHeader, 'no-store');
      q.response.contentLength = bytes.length;
      q.response.add(bytes);
      await q.response.flush();
    } finally {
      _readingClipboard = false;
    }
  }

  Future<Json> _pullClipboard(String key) async {
    final peer = peers[key], grant = trusted[key], endpoint = server;
    if (key == id || grant == null) throw const FormatException('请先配对设备');
    if (!active || endpoint == null || peer?['online'] != true) {
      throw const FormatException('设备离线，请让对方打开 硬传');
    }
    if (peer?['stats']?['clipboard'] != _clipboardProtocol) {
      throw const FormatException('对方暂不支持获取剪贴板，请将两端更新至 0.2.13 或更高版本');
    }
    if (_pullingClipboard) throw const FormatException('正在获取剪贴板，请稍候');
    _pullingClipboard = true;
    try {
      final response = await request(
        key,
        'clipboard',
        data: {'version': _clipboardProtocol},
      );
      final bytes = BytesBuilder(copy: false);
      await for (final part in response.timeout(const Duration(seconds: 20))) {
        if (bytes.length + part.length > _clipboardWireLimit) {
          throw const FormatException('剪贴板内容过大，请改用文件传输');
        }
        bytes.add(part);
      }
      final payload = await _decodeClipboard(bytes.takeBytes());
      if (!active ||
          _stopping ||
          server != endpoint ||
          !identical(trusted[key], grant) ||
          peers[key]?['online'] != true) {
        throw const FormatException('连接已变更，请重新获取');
      }
      await native('clipboardWrite', payload);
      return {
        'kind': payload['kind'],
        'count': (payload['files'] as List?)?.length ?? 1,
      };
    } finally {
      _pullingClipboard = false;
    }
  }
}
