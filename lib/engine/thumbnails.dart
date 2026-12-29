part of 'desk.dart';

// Never decode an arbitrary picture from a paired device as a thumbnail.
// Bound compressed length, format and dimensions (including Office covers).
bool _smallImage(Uint8List bytes) {
  if (bytes.length < 24) return false;
  final data = ByteData.sublistView(bytes);
  bool valid(int w, int h) => w > 0 && h > 0 && w <= 1024 && h <= 1024;
  if (data.getUint32(0) == 0x89504e47 &&
      data.getUint32(4) == 0x0d0a1a0a &&
      data.getUint32(12) == 0x49484452) {
    return valid(data.getUint32(16), data.getUint32(20));
  }
  if (data.getUint16(0) != 0xffd8) return false;
  var i = 2;
  while (i + 9 <= bytes.length && bytes[i++] == 0xff) {
    final marker = bytes[i++];
    if (marker == 0xff) {
      i--;
      continue;
    }
    if (marker == 0xda || marker == 0xd9) return false;
    final length = data.getUint16(i);
    if (length < 2 || i + length > bytes.length) return false;
    if (marker >= 0xc0 && marker <= 0xc3 && length >= 7) {
      return valid(data.getUint16(i + 3), data.getUint16(i + 5));
    }
    i += length;
  }
  return false;
}

Json _validateThumbnail(Json result, String kind) {
  final data = result['data'];
  if (data is String &&
      data.length <= 512 << 10 &&
      _smallImage(base64Decode(data))) {
    return {'data': data};
  }
  final lines = result['lines'];
  if (officeKind(kind) &&
      lines is List &&
      lines.isNotEmpty &&
      lines.length <= 6 &&
      lines.every((line) => line is String && line.length <= 80)) {
    return {'lines': lines};
  }
  return {};
}

Future<Json> _officeImage(String absolute, String kind) => Isolate.run(() {
  try {
    if (const {
      '.doc',
      '.xls',
      '.ppt',
    }.contains(p.extension(absolute).toLowerCase())) {
      return legacyCover(absolute, kind);
    }
    return officeCover(absolute, kind, _smallImage);
  } catch (_) {
    return <String, dynamic>{};
  }
});

extension _Thumbnails on Desk {
  // Share decoder capacity between chat cards, file listings and peer
  // requests. Hand a slot straight to a waiting caller to avoid oversubscription.
  Future<T> _decodeCover<T>(Future<T> Function() decode) async {
    if (_decoding >= 2) {
      final ready = Completer<void>();
      _decodeWaiters.add(ready);
      await ready.future;
    } else {
      _decoding++;
    }
    try {
      return await decode();
    } finally {
      if (_decodeWaiters.isEmpty) {
        _decoding--;
      } else {
        _decodeWaiters.removeAt(0).complete();
      }
    }
  }

  Future<Json> _thumbnail(String device, Json args) async {
    if (!active || _stopping) return {};
    if (device != id && !trusted.containsKey(device)) {
      throw const FormatException('请先配对设备');
    }
    final scope = _scope(device);
    _checkScope(args['shareId'], device);
    final path = args['path'],
        size = args['size'],
        time = args['time'],
        stamp = args['stamp'];
    if (scope == null ||
        path is! String ||
        path.length > 4096 ||
        size is! int ||
        size <= 0 ||
        time is! int ||
        (stamp != null && !validId(stamp))) {
      return {};
    }
    final kind = thumbnailKind(path);
    if (kind == null) return {};
    for (final segment in path.split('/')) {
      checkedName(segment);
    }
    final request = <String, dynamic>{
      'path': path,
      'shareId': scope,
      'size': size,
      'time': time,
      'stamp': ?stamp,
    };
    // Only keep one version per path. A replacement that preserved its
    // size and timestamp must not resurrect the old cover after restart.
    final key = sha256
        .convert(utf8.encode(jsonEncode([1, device, scope, path])))
        .toString();
    final version = jsonEncode([size, time, stamp]);
    final generation = _covers.generation;
    final pending = '$generation:$key:$version';
    final inflight = _generating[pending];
    if (inflight != null) return inflight;
    if (_generating.length >= 32) throw const FormatException('缩略图队列繁忙');
    final source = share;
    bool same(FileStat stat) =>
        stat.type == FileSystemEntityType.file &&
        stat.size == size &&
        stat.modified.millisecondsSinceEpoch == time;
    void check() {
      if (device != id && !trusted.containsKey(device) ||
          !active ||
          _stopping) {
        throw const FormatException('设备连接已暂停');
      }
      _checkScope(scope, device);
    }

    Future<Json> read() async {
      String? absolute;
      if (device == id) {
        absolute = await source.resolve(path);
        if (!same(await FileStat.stat(absolute))) return {};
      }
      check();
      final cached = _covers.read(key);
      if (cached != null) {
        if (cached['version'] == version) {
          try {
            final hit = _validateThumbnail(cached, kind);
            if (hit.isNotEmpty) return hit;
          } on FormatException {
            // A damaged cache record can be regenerated.
          }
        }
        _covers.discard(key);
      }
      final Json result;
      if (absolute != null) {
        // Limit expensive decoding independently from transfers and network
        // waits. Two devices browsing one another must not starve each other.
        final local = absolute;
        result = await _decodeCover<Json>(() async {
          check();
          if (local != await source.resolve(path)) return {};
          if (officeKind(kind)) return _officeImage(local, kind);
          return {
            'data': await native('thumbnail', {'path': local, 'size': 192}),
          };
        });
        if (!same(await FileStat.stat(absolute)) ||
            absolute != await source.resolve(path)) {
          return {};
        }
      } else {
        if (peers[device]?['online'] != true) return {};
        result = await body(
          await this.request(device, 'thumbnail', data: request),
          limit: 530000,
        );
      }
      check();
      final value = _validateThumbnail(result, kind);
      if (value.isNotEmpty && generation == _covers.generation) {
        _covers.write(key, device, {...value, 'version': version});
      }
      return value;
    }

    return _generating[pending] = read().whenComplete(() {
      _generating.remove(pending);
    });
  }
}
