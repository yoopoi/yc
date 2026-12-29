part of 'desk.dart';

// A chat item can share its backing file with another conversation. Index
// covers by message so deleting a conversation also purges its cached images.
String _chatCoverKey(String peer, String token) =>
    sha256.convert(utf8.encode('chat1:$peer:$token')).toString();

const _gifByteLimit = 8 << 20;

// Inspect the frame descriptors without decoding the full animation. Bound
// both the logical canvas and frame count before handing it to the UI codec.
bool _inlineGif(Uint8List bytes) {
  if (bytes.length < 14) return false;
  final header = String.fromCharCodes(bytes, 0, 6);
  if (header != 'GIF89a' && header != 'GIF87a') return false;
  final data = ByteData.sublistView(bytes);
  int word(int at) => data.getUint16(at, Endian.little);
  final width = word(6), height = word(8);
  final pixels = width * height;
  if (pixels <= 0 || pixels > 4 << 20 || width > 4096 || height > 4096) {
    return false;
  }
  int palette(int flags) => flags & 128 == 0 ? 0 : 6 << (flags & 7);
  var at = 13 + palette(bytes[10]);
  var frames = 0;
  while (at < bytes.length) {
    final type = bytes[at++];
    if (type == 0x3b) return frames > 0;
    if (type == 0x2c) {
      if (at + 9 > bytes.length ||
          word(at) + word(at + 4) > width ||
          word(at + 2) + word(at + 6) > height ||
          word(at + 4) == 0 ||
          word(at + 6) == 0) {
        return false;
      }
      frames++;
      if (frames > 500 || pixels * frames > 192 << 20) return false;
      at += 10 + palette(bytes[at + 8]); // descriptor, palette, LZW size
    } else if (type == 0x21) {
      at++; // extension label
    } else {
      return false;
    }
    while (at < bytes.length && bytes[at] != 0) {
      at += bytes[at] + 1;
    }
    at++;
  }
  return false;
}

extension _ChatMedia on Desk {
  Future<Json> _chatMedia(String op, Json a) async {
    final peer = a['device'], token = a['id'];
    if (peer is! String ||
        token is! String ||
        !validId(peer) ||
        !validId(token) ||
        !_canChatWith(peer) ||
        _stopping) {
      throw const FormatException('请选择有效的会话附件');
    }
    final file = await _chatPreviewFile(peer, token);
    // Chat treats TypeScript as source code.
    final kind = file.path.toLowerCase().endsWith('.ts')
        ? null
        : thumbnailKind(file.path);
    if (op == 'chatExport') {
      final action = a['action'];
      if (platform != 'Android' ||
          !const {'album', 'downloads', 'share'}.contains(action) ||
          action == 'album' && kind != 'image' && kind != 'video') {
        throw const FormatException('不支持此文件的导出方式');
      }
      if (!_canChatWith(peer) || _store.get(token, peer) == null) {
        throw const FormatException('会话或附件已删除');
      }
      final result = await native('chatExport', {
        'path': file.path,
        'action': action,
        'kind': ?kind,
      });
      if (result == null) return {'cancelled': true};
      return {'name': result is String ? result : p.basename(file.path)};
    }
    if (kind == null) return {};
    final before = await file.stat();
    if (before.type != FileSystemEntityType.file || before.size == 0) return {};
    final animate =
        a['animate'] == true &&
        file.path.toLowerCase().endsWith('.gif') &&
        before.size <= _gifByteLimit &&
        settings['eink'] != true &&
        settings['powerSave'] != true;
    final generation = _covers.generation;
    final key = _chatCoverKey(peer, token);
    String version(FileStat stat) => jsonEncode([
      stat.size,
      stat.modified.microsecondsSinceEpoch,
      stat.changed.microsecondsSinceEpoch,
    ]);
    final stamp = version(before);
    final pending = '$generation:$key:$stamp:$animate';
    final inflight = _generating[pending];
    if (inflight != null) return inflight;
    if (_generating.length >= 64) throw const FormatException('缩略图队列繁忙');

    bool live() =>
        !_stopping &&
        _canChatWith(peer) &&
        generation == _covers.generation &&
        _store.get(token, peer) != null;
    Future<bool> current() async {
      if (!live()) return false;
      try {
        final local = await _chatPreviewFile(peer, token);
        return local.path == file.path &&
            version(await local.stat()) == stamp &&
            live();
      } on FormatException {
        return false;
      }
    }

    Json validated(Json raw) {
      final value = _validateThumbnail(raw, kind);
      final duration = raw['durationMs'];
      if (kind == 'video' && duration is int && duration > 0) {
        value['durationMs'] = duration;
      }
      return value;
    }

    Future<Json> read() async {
      // Animated originals are bounded and only live in the visible widget.
      // Never persist a copy of the original in the thumbnail database.
      if (animate) {
        final gif = await _decodeCover<Uint8List?>(() async {
          if (!await current()) return null;
          final input = await file.open();
          try {
            final bytes = await input.read(before.size);
            return bytes.length == before.size && _inlineGif(bytes)
                ? bytes
                : null;
          } finally {
            await input.close();
          }
        });
        if (gif != null &&
            await current() &&
            settings['eink'] != true &&
            settings['powerSave'] != true) {
          return {'bytes': gif};
        }
      }
      if (!live()) return {};
      final cached = _covers.read(key);
      if (cached != null) {
        if (cached['version'] == stamp) {
          try {
            final value = validated(cached);
            if (value.isNotEmpty) return value;
          } on FormatException {
            // Regenerate a corrupt record below.
          }
        }
        _covers.discard(key);
      }
      final result = await _decodeCover<Json>(() async {
        if (!await current()) return {};
        if (officeKind(kind)) return _officeImage(file.path, kind);
        final image = await native('thumbnail', {
          'path': file.path,
          'size': 256,
          if (kind == 'video') 'metadata': true,
        });
        return image is Map ? Json.from(image) : {'data': image};
      });
      if (!await current()) return {};
      final value = validated(result);
      if (value.isNotEmpty) {
        _covers.write(key, peer, {...value, 'version': stamp});
      }
      return value;
    }

    return _generating[pending] = read()
        .then<Json>((value) {
          final data = value.remove('data');
          if (data is String) value['bytes'] = base64Decode(data);
          return value;
        })
        .whenComplete(() {
          _generating.remove(pending);
        });
  }
}
