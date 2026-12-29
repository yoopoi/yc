part of 'preview.dart';

class Drawing extends Preview {
  final entities = <Entity>[];
  final layers = <String>{};
  int skipped = 0;
}

typedef Point2 = math.Point<double>;

class Entity {
  final String layer;
  final List<Point2> points;
  final double radius;
  final double angle;
  final double sweep;
  final String? label;
  Entity(
    this.layer,
    this.points, {
    this.radius = 0,
    this.angle = 0,
    this.sweep = math.pi * 2,
    this.label,
  });
}

Drawing _dxf(Uint8List bytes) => (DxfParser()..add(bytes)).finish();

/// Incremental reader for text DXF files. Only the current group value and
/// geometry of interest are retained. HEADER, TABLES, BLOCKS, comments and
/// unsupported entities can be very large and are not decoded into strings.
class DxfParser {
  static const _maxEntities = 150000;
  static const _maxPoints = 500000;
  static const _maxPolyline = 150000;
  static const _maxLayers = 8192;
  static const _maxLabels = 20000;
  static const _maxLabelUnits = 1 << 20;
  final _drawing = Drawing();

  // Buffer a single line, including any partial UTF-8 sequence between
  // chunks. Ignored group values are skipped even when a line is huge.
  final _line = Uint8List(16 << 10);
  int _length = 0;
  bool _afterCr = false, _ignore = false, _done = false;
  int? _code;

  bool _section = false, _active = false;
  String? _kind;
  String _layer = '0', _label = '';
  final _numbers = <int, double>{};
  final _xs = <double>[], _ys = <double>[];
  int _points = 0, _labels = 0, _labelUnits = 0;

  void add(Uint8List bytes) {
    for (var i = 0; i < bytes.length && !_done; i++) {
      final byte = bytes[i];
      if (_afterCr) {
        _afterCr = false;
        if (byte == 10) continue;
      }
      if (byte == 13 || byte == 10) {
        _afterCr = byte == 13;
        _endLine();
      } else if (byte == 0) {
        throw const FormatException('暂不支持二进制 DXF，请使用文本格式的 DXF。');
      } else if (!_ignore) {
        if (_length == _line.length) {
          throw const FormatException('DXF 单行数据过长，无法解析。');
        }
        _line[_length++] = byte;
      }
    }
  }

  void _endLine() {
    if (_ignore) {
      _ignore = false;
      _code = null;
      return;
    }
    final value = const Utf8Decoder(
      allowMalformed: true,
    ).convert(_line, 0, _length).trim();
    _length = 0;
    final code = _code;
    if (code == null) {
      if (value.isEmpty) return;
      if (value == 'AutoCAD Binary DXF') {
        throw const FormatException('暂不支持二进制 DXF，请使用文本格式的 DXF。');
      }
      final next = int.tryParse(value, radix: 10);
      if (next == null) throw const FormatException('DXF 组码无效，请检查图纸格式。');
      _code = next;
      _ignore = !_needed(next);
      return;
    }
    _code = null;
    switch (code) {
      case 0:
        _begin(value);
      case 2:
        _active = value == 'ENTITIES';
        _section = false;
      case 8:
        _layer = value;
      case 1:
        final text = value.replaceAll(r'\P', '\n');
        _label = text.substring(0, math.min(256, text.length));
      default:
        final number = double.tryParse(value);
        if (number == null || !number.isFinite || number.abs() > 1e12) {
          _skip();
        } else if (_kind == 'LWPOLYLINE' && (code == 10 || code == 20)) {
          final coords = code == 10 ? _xs : _ys;
          if (coords.length >= _maxPolyline ||
              coords.length >= _maxPoints - _points) {
            _skip();
          } else {
            coords.add(number);
          }
        } else {
          _numbers[code] = number;
        }
    }
  }

  bool _needed(int code) {
    if (code == 0) return true;
    if (_section) return code == 2;
    if (_kind == null) return false;
    return switch (code) {
      8 || 10 || 20 => true,
      11 || 21 => _kind == 'LINE',
      40 => _kind == 'ARC' || _kind == 'CIRCLE',
      50 || 51 => _kind == 'ARC',
      70 => _kind == 'LWPOLYLINE',
      1 => _kind == 'TEXT' || _kind == 'MTEXT',
      _ => false,
    };
  }

  void _skip() {
    _kind = null;
    _drawing.skipped++;
  }

  void _begin(String kind) {
    _emit();
    _kind = null;
    _section = kind == 'SECTION';
    if (kind == 'EOF') {
      _done = true;
    } else if (_section || kind == 'ENDSEC') {
      _active = false;
    } else if (_active) {
      if (_drawing.entities.length >= _maxEntities ||
          _points >= _maxPoints ||
          !const {
            'LINE',
            'ARC',
            'CIRCLE',
            'LWPOLYLINE',
            'TEXT',
            'MTEXT',
          }.contains(kind)) {
        _skip();
        return;
      }
      _kind = kind;
      _numbers.clear();
      _xs.clear();
      _ys.clear();
      _layer = '0';
      _label = '';
    }
  }

  double _at(int code) => _numbers[code] ?? 0;

  void _emit() {
    final kind = _kind;
    if (kind == null) return;
    final existing = _drawing.layers.lookup(_layer);
    if (existing == null &&
        (_drawing.layers.length >= _maxLayers || _layer.length > 255)) {
      _skip();
      return;
    }
    final layer = existing ?? _layer;
    Point2 origin() => Point2(_at(10), _at(20));
    final Entity entity;
    switch (kind) {
      case 'LINE':
        entity = Entity(layer, [origin(), Point2(_at(11), _at(21))]);
      case 'ARC' || 'CIRCLE':
        final arc = kind == 'ARC';
        entity = Entity(
          layer,
          [origin()],
          radius: _at(40).abs(),
          angle: arc ? _at(50) * math.pi / 180 : 0,
          sweep: arc ? (_at(51) - _at(50)) % 360 * math.pi / 180 : math.pi * 2,
        );
      case 'LWPOLYLINE':
        if (_xs.length < 2 || _xs.length != _ys.length) {
          _skip();
          return;
        }
        final points = List.generate(_xs.length, (i) => Point2(_xs[i], _ys[i]));
        if (_at(70).toInt().isOdd) points.add(points.first);
        entity = Entity(layer, points);
      case 'TEXT' || 'MTEXT':
        if (_labels >= _maxLabels ||
            _labelUnits + _label.length > _maxLabelUnits) {
          _skip();
          return;
        }
        _labels++;
        _labelUnits += _label.length;
        entity = Entity(layer, [origin()], label: _label);
      default:
        return;
    }
    if (_points + entity.points.length > _maxPoints) {
      _skip();
      return;
    }
    _points += entity.points.length;
    _drawing.entities.add(entity);
    _drawing.layers.add(layer);
  }

  Drawing finish() {
    if (!_done) {
      if (_length != 0 || _ignore) _endLine();
      if (_code != null) throw const FormatException('DXF 组码缺少对应的值。');
      _emit();
      _done = true;
    }
    if (_drawing.entities.isEmpty) {
      throw const FormatException('未找到可预览的二维图元，请使用 CAD 软件查看完整图纸。');
    }
    return _drawing;
  }
}

class DwgPreview extends Preview {
  final String version;
  final Uint8List? image;
  DwgPreview(this.version, this.image);
}

// ODA DWG specification §14.2. Preview data can be absent or encrypted.
DwgPreview _dwg(Uint8List bytes) {
  final version = ascii.decode(bytes.take(6).toList(), allowInvalid: true);
  if (!RegExp(r'^AC\d{4}$').hasMatch(version)) {
    throw const FormatException('无法识别 DWG 版本。');
  }
  final data = ByteData.sublistView(bytes);
  int long(int pos) => data.getUint32(pos, Endian.little);
  if (bytes.length >= 17) {
    final preview = long(13);
    if (preview > 0 &&
        preview + 21 < bytes.length &&
        bytes[preview] == 0x1f &&
        bytes[preview + 1] == 0x25) {
      final count = bytes[preview + 20];
      for (int i = 0; i < count; i++) {
        final item = preview + 21 + 9 * i;
        if (item + 9 > bytes.length) break;
        final start = long(item + 1);
        final size = long(item + 5);
        if (size < 40 || size > 4 << 20 || start + size > bytes.length) {
          continue;
        }
        if (data.getUint32(start) == 0x89504e47 &&
            data.getUint32(start + 4) == 0x0d0a1a0a &&
            data.getUint32(start + 16) <= 4096 &&
            data.getUint32(start + 20) <= 4096) {
          return DwgPreview(
            version,
            Uint8List.sublistView(bytes, start, start + size),
          );
        }
        if (bytes[item] == 2 &&
            long(start) == 40 &&
            long(start + 4) <= 4096 &&
            long(start + 8) <= 4096) {
          final depth = data.getUint16(start + 14, Endian.little);
          if (![1, 4, 8, 16, 24, 32].contains(depth)) continue;
          final palette = long(start + 32) != 0
              ? long(start + 32)
              : depth <= 8
              ? 1 << depth
              : 0;
          if (palette > 256 || 40 + 4 * palette >= size) continue;
          final bmp = Uint8List(14 + size);
          ByteData.sublistView(bmp)
            ..setUint16(0, 0x424d)
            ..setUint32(2, bmp.length, Endian.little)
            ..setUint32(10, 54 + 4 * palette, Endian.little);
          bmp.setRange(14, bmp.length, bytes, start);
          return DwgPreview(version, bmp);
        }
      }
    }
  }
  return DwgPreview(version, null);
}
