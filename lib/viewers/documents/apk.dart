part of 'preview.dart';

class ApkInfo extends Preview {
  final fields = <String, String>{};
  final permissions = <String>{};
  void visit(String tag, Map<String, String> attrs) {
    switch (tag) {
      case 'manifest':
        for (final field in const {
          'package': '包名',
          'versionName': '版本',
          'versionCode': '版本号',
        }.entries) {
          if (attrs.containsKey(field.key)) {
            fields[field.value] = attrs[field.key]!;
          }
        }
      case 'uses-sdk':
        if (attrs['minSdkVersion'] != null) {
          fields['最低 API'] = attrs['minSdkVersion']!;
        }
        if (attrs['targetSdkVersion'] != null) {
          fields['目标 API'] = attrs['targetSdkVersion']!;
        }
      case 'uses-permission' || 'uses-permission-sdk-23':
        if (attrs['name'] != null) permissions.add(attrs['name']!);
    }
  }
}

ApkInfo _apk(_Package book) =>
    _manifest(book.read('AndroidManifest.xml'), book.entries.keys);

ApkInfo _manifest(Uint8List content, Iterable<String> names) {
  final info = ApkInfo();
  if (content.first == 3) {
    _BinaryManifest(content).parse(info);
  } else {
    final root = _xml(content);
    for (final element in [root, ...root.childElements]) {
      info.visit(element.name.local, {
        for (final a in element.attributes) a.name.local: a.value,
      });
    }
  }
  if (!info.fields.containsKey('包名')) {
    throw const FormatException('未识别到有效的 APK 清单。');
  }
  final architectures = names
      .where((s) => s.startsWith('lib/') && s.endsWith('.so'))
      .map((e) => e.split('/')[1])
      .toSet();
  if (architectures.isNotEmpty) {
    info.fields['原生架构'] = architectures.take(12).join('  ·  ');
  }
  return info;
}

// ResStringPool_header and ResXMLTree_attrExt in Android's ResourceTypes.h.
// Read the string pool on demand; no package code or resources are executed.
class _BinaryManifest {
  final Uint8List bytes;
  late final data = ByteData.sublistView(bytes);
  _BinaryManifest(this.bytes);
  int _short(int pos) => data.getUint16(pos, Endian.little);
  int _long(int pos) => data.getUint32(pos, Endian.little);
  int _pool = 0;
  final _cache = <int, String>{};

  String _string(int id) => _cache.putIfAbsent(id, () {
    if (_pool == 0 || id >= _long(_pool + 8)) return '';
    final offset = _long(_pool + _short(_pool + 2) + id * 4);
    var pos = _pool + _long(_pool + 20) + offset;
    final utf = _long(_pool + 16) & 0x100 != 0;
    if (utf) {
      pos += bytes[pos] & 0x80 == 0 ? 1 : 2;
      int length = bytes[pos++];
      if (length & 0x80 != 0) length = ((length & 0x7f) << 8) | bytes[pos++];
      return utf8.decode(
        Uint8List.sublistView(bytes, pos, pos + math.min(length, 1024)),
        allowMalformed: true,
      );
    }
    final length = _short(pos);
    if (length > 1024) return '';
    return String.fromCharCodes(
      Iterable.generate(length, (i) => _short(pos + 2 + i * 2)),
    );
  });

  void parse(ApkInfo info) {
    int pos = _short(2);
    while (pos + 8 <= bytes.length) {
      final length = _long(pos + 4);
      final header = _short(pos + 2);
      if (header < 8 || length < header || pos + length > bytes.length) {
        throw const FormatException('APK 清单数据不完整。');
      }
      switch (_short(pos)) {
        case 1:
          _pool = pos;
        case 0x102:
          final ext = pos + header;
          final tag = _string(_long(ext + 4));
          if (!const {
            'manifest',
            'uses-sdk',
            'uses-permission',
            'uses-permission-sdk-23',
          }.contains(tag)) {
            break;
          }
          final start = ext + _short(ext + 8);
          final stride = _short(ext + 10);
          final count = _short(ext + 12);
          if (stride < 20 || start + stride * count > pos + length) {
            throw const FormatException('APK 清单属性格式无效。');
          }
          final attrs = <String, String>{};
          for (int i = 0; i < count; i++) {
            final ptr = start + i * stride;
            final raw = _long(ptr + 8);
            final value = _long(ptr + 16);
            attrs[_string(_long(ptr + 4))] = raw != 0xffffffff
                ? _string(raw)
                : switch (bytes[ptr + 15]) {
                    3 => _string(value),
                    1 => '@0x${value.toRadixString(16)}',
                    _ => value.toString(),
                  };
          }
          info.visit(tag, attrs);
      }
      pos += length;
    }
  }
}
