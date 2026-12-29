import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// Text for small legacy Office covers. Call in the thumbnail worker isolate.
/// Never executes Office, decodes embedded objects, or searches unallocated
/// bytes for strings (old revisions may still be present in compound files).
Map<String, dynamic> legacyCover(String path, String kind) {
  if (!const {'word', 'sheet', 'slide'}.contains(kind)) return {};
  try {
    final input = File(path).openSync();
    try {
      final doc = _Compound(input);
      if (doc.streams.containsKey('EncryptedPackage')) return {};
      List<String> lines = [];
      try {
        lines = switch (kind) {
          'word' => _word(doc),
          'sheet' => _sheet(doc),
          _ => _slide(doc),
        };
      } on FormatException {
        // A large or unsupported document may still have a readable title.
      } on RangeError {
        // Truncated stream or record.
      }
      if (lines.isEmpty) lines = _summary(doc);
      return lines.isEmpty ? {} : {'lines': lines};
    } finally {
      input.closeSync();
    }
  } on FileSystemException {
    return {};
  } on FormatException {
    return {};
  } on RangeError {
    return {};
  }
}

void _check(bool valid) {
  if (!valid) throw const FormatException('Invalid or unsupported Office data');
}

extension on ByteData {
  int u16(int offset) => getUint16(offset, Endian.little);
  int u32(int offset) => getUint32(offset, Endian.little);
  ByteData part(int pos, int count) =>
      ByteData.sublistView(this, pos, pos + count);
  Uint8List bytes(int pos, int count) =>
      Uint8List.sublistView(this, pos, pos + count);
  String text(int pos, int count, bool wide) => wide
      ? String.fromCharCodes(List.generate(count, (i) => u16(pos + 2 * i)))
      : latin1.decode(bytes(pos, count));
}

String _clean(String text) {
  final value = text
      .replaceAll(
        RegExp(r'[\x00-\x08\x0a-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]'),
        ' ',
      )
      .trim();
  if (value.length <= 80) return value;
  return value.substring(0, value.codeUnitAt(79) >> 10 == 0x36 ? 79 : 80);
}

List<String> _lines(String text) => text
    .split(RegExp(r'[\r\n\v\x07]+'))
    .map(_clean)
    .where((s) => s.isNotEmpty)
    .take(6)
    .toList();

// MS-CFB v3/v4. Only root-level streams are eligible. Never walk into an
// embedded object or VBA storage. Sector chains and all allocations have caps.
class _Compound {
  _Compound(this.input) {
    final h = _read(0, 512);
    _check(h.u32(0) == 0xe011cfd0 && h.u32(4) == 0xe11ab1a1);
    _check(h.u16(28) == 0xfffe && h.u16(32) == 6 && h.u32(56) == 4096);
    _check(
      (h.u16(26) == 3 && h.u16(30) == 9) || (h.u16(26) == 4 && h.u16(30) == 12),
    );
    sector = 1 << h.u16(30);
    sectors = input.lengthSync() ~/ sector - 1;
    final count = h.u32(44);
    _check(count > 0 && count * sector <= 1 << 20 && count <= sectors);
    var difat = h;
    var next = h.u32(68);
    var offset = 76;
    while (fat.length < count) {
      if (offset == difat.lengthInBytes - (difat == h ? 0 : 4)) {
        difat = _sector(next);
        next = difat.u32(sector - 4);
        offset = 0;
      }
      fat.add(_sector(difat.u32(offset)));
      offset += 4;
    }
    directory = _chain(h.u32(48), 512 << 10, directory: true);
    _check(directory.getUint8(66) == 5);
    miniStart = h.u32(60);
    miniBytes = math.min(h.u32(64) * sector, 128 << 10);
    final queue = [directory.u32(76)];
    final visited = <int>{};
    while (queue.isNotEmpty) {
      final id = queue.removeLast();
      if (id == 0xffffffff) continue;
      _check(id > 0 && visited.add(id));
      final entry = directory.part(id * 128, 128);
      queue.addAll([entry.u32(68), entry.u32(72)]);
      if (entry.getUint8(66) != 2) continue;
      final size = entry.u16(64);
      _check(size >= 2 && size <= 64 && size.isEven);
      final name = entry.text(0, size ~/ 2 - 1, true);
      streams[name] = entry;
    }
  }

  final RandomAccessFile input;
  final fat = <ByteData>[];
  final streams = <String, ByteData>{};
  late final int sector, sectors, miniStart, miniBytes;
  late final ByteData directory;
  late final miniFat = _chain(miniStart, miniBytes);
  late final miniData = _chain(
    directory.u32(116),
    math.min(directory.u32(120), 512 << 10),
  );

  ByteData _read(int pos, int n) {
    input.setPositionSync(pos);
    final bytes = input.readSync(n);
    _check(bytes.length == n);
    return ByteData.sublistView(bytes);
  }

  ByteData _sector(int id) {
    _check(id < sectors);
    return _read((id + 1) * sector, sector);
  }

  ByteData _chain(
    int id,
    int length, {
    bool mini = false,
    bool directory = false,
  }) {
    final data = BytesBuilder(copy: false);
    final seen = <int>{};
    while (data.length < length && id != 0xfffffffe) {
      _check(seen.add(id));
      if (mini) {
        data.add(miniData.bytes(id * 64, 64));
        id = miniFat.u32(id * 4);
      } else {
        // Coalesce consecutive sectors into one read, including large tables.
        final start = id;
        var run = 0;
        do {
          _check(id < sectors);
          run++;
          id = fat[id * 4 ~/ sector].u32(id * 4 % sector);
        } while (id == start + run &&
            data.length + run * sector < length &&
            seen.add(id));
        data.add(
          Uint8List.sublistView(_read((start + 1) * sector, run * sector)),
        );
      }
    }
    _check(directory || data.length >= length);
    final bytes = data.takeBytes();
    return ByteData.sublistView(bytes, 0, math.min(length, bytes.length));
  }

  ByteData? stream(String name, {int limit = 2 << 20}) {
    final entry = streams[name];
    if (entry == null) return null;
    final size = entry.u32(120);
    return _chain(entry.u32(116), math.min(size, limit), mini: size < 4096);
  }
}

// MS-OLEPS SummaryInformation. Only title and subject, never author or comments.
List<String> _summary(_Compound doc) {
  final data = doc.stream('\u0005SummaryInformation', limit: 64 << 10);
  if (data == null || data.u16(0) != 0xfffe || data.u32(24) < 1) return [];
  final section = data.u32(44);
  final count = data.u32(section + 4);
  _check(count <= 256);
  final properties = <int, int>{
    for (int i = 0; i < count; i++)
      data.u32(section + 8 + 8 * i): section + data.u32(section + 12 + 8 * i),
  };
  final encoding = properties[1];
  final page = encoding == null ? 1252 : data.u16(encoding + 4);
  final lines = <String>[];
  for (final id in [2, 3]) {
    final pos = properties[id];
    if (pos == null) continue;
    final type = data.u32(pos);
    final count = data.u32(pos + 4);
    if (count < 1 || count > 4096) continue;
    String text;
    if (type == 31 || type == 30 && page == 1200) {
      text = data.text(pos + 8, count, true);
    } else if (type == 30) {
      final bytes = data.bytes(pos + 8, count);
      if (page != 1252 && page != 65001 && bytes.any((b) => b >= 128)) continue;
      text = page == 65001 ? utf8.decode(bytes) : latin1.decode(bytes);
    } else {
      continue;
    }
    final line = _clean(text);
    if (line.isNotEmpty) lines.add(line);
  }
  return lines;
}

// MS-DOC: follow the CLX piece table in the selected table stream. CPs outside
// ccpText are other stories (footnotes, headers, annotations, etc.).
List<String> _word(_Compound doc) {
  final body = doc.stream('WordDocument');
  if (body == null || body.u16(0) != 0xa5ec || body.u16(2) < 0xc1) return [];
  final flags = body.u16(10);
  if (flags & 0x8100 != 0) return [];
  final table = doc.stream(flags & 0x200 != 0 ? '1Table' : '0Table');
  if (table == null) return [];
  final clx = table.part(body.u32(418), body.u32(422));
  int pos = 0;
  while (clx.getUint8(pos) == 1) {
    pos += 3 + clx.u16(pos + 1);
  }
  _check(clx.getUint8(pos) == 2);
  final plc = clx.part(pos + 5, clx.u32(pos + 1));
  _check(plc.lengthInBytes % 12 == 4 && plc.u32(0) == 0);
  final pieces = plc.lengthInBytes ~/ 12;
  final max = math.min(body.u32(76), 2048);
  final out = StringBuffer();
  for (var i = 0; i < pieces && out.length < max; i++) {
    final length = math.min(plc.u32(4 * i + 4), max) - plc.u32(4 * i);
    _check(length > 0);
    final location = plc.u32((pieces + 1) * 4 + i * 8 + 2);
    final wide = location & 0x40000000 == 0;
    final start = (location & 0x3fffffff) ~/ (wide ? 1 : 2);
    out.write(body.text(start, length, wide));
  }
  return _lines(
    out.toString().replaceAll(RegExp(r'\x13[^\x14\x15]*(?:\x14|\x15|$)'), ''),
  );
}

// MS-XLS BIFF8. Resolve strings through actual cells of the first visible
// worksheet. Unused shared strings and cells of other sheets stay private.
List<String> _sheet(_Compound doc) {
  final data = doc.stream('Workbook') ?? doc.stream('Book');
  if (data == null || data.u16(0) != 0x0809 || data.u16(4) != 0x0600) return [];
  final strings = <String>[];
  int? start;
  String name = '';
  for (int pos = 0, n = 0; pos + 4 <= data.lengthInBytes && n < 20000; n++) {
    final type = data.u16(pos);
    if (type == 0x2f) return []; // FilePass
    if (type == 0x0a) break;
    final r = data.part(pos + 4, data.u16(pos + 2));
    pos += 4 + r.lengthInBytes;
    if (type == 0x85 && start == null && r.u16(4) == 0) {
      start = r.u32(0);
      name = _clean(r.text(8, r.getUint8(6), r.getUint8(7) & 1 == 1));
    } else if (type == 0xfc && strings.isEmpty) {
      // Only complete entries from the first SST record, no partial strings.
      int at = 8;
      final total = math.min(r.u32(4), 1024);
      while (strings.length < total && at + 3 <= r.lengthInBytes) {
        final length = r.u16(at);
        final flags = r.getUint8(at + 2);
        final wide = flags & 1 != 0;
        at += 3;
        var extra = 0;
        if (flags & 8 != 0) {
          extra += 4 * r.u16(at);
          at += 2;
        }
        if (flags & 4 != 0) {
          extra += r.u32(at);
          at += 4;
        }
        final end = at + length * (wide ? 2 : 1);
        if (end > r.lengthInBytes) break;
        strings.add(r.text(at, math.min(length, 80), wide));
        at = end + extra;
      }
    }
  }
  if (start == null ||
      data.u16(start) != 0x0809 ||
      data.u16(start + 6) != 0x10) {
    return [];
  }
  final rows = <int, List<String>>{};
  for (int pos = start, n = 0; pos + 4 <= data.lengthInBytes && n < 4096; n++) {
    final type = data.u16(pos);
    if (type == 0x0a) break;
    final r = data.part(pos + 4, data.u16(pos + 2));
    pos += 4 + r.lengthInBytes;
    if (r.lengthInBytes < 8) continue;
    final row = r.u16(0), col = r.u16(2);
    if (col >= 6 || rows.length == 6 && !rows.containsKey(row)) continue;
    void put(int column, String value) {
      if (column >= 6 || value.isEmpty) return;
      (rows[row] ??= List.filled(6, ''))[column] = _clean(
        value,
      ).replaceAll('\t', ' ');
    }

    switch (type) {
      case 0xfd: // LabelSst
        final index = r.u32(6);
        if (index < strings.length) put(col, strings[index]);
      case 0x204: // Label
        put(col, r.text(9, math.min(80, r.u16(6)), r.getUint8(8) & 1 != 0));
      case 0x203: // Number
        put(col, _number(r.getFloat64(6, Endian.little)));
      case 0x27e: // RK
        put(col, _rk(r.u32(6)));
      case 0xbd: // MulRK
        for (int i = 0; col + i < 6 && 12 + 6 * i <= r.lengthInBytes; i++) {
          put(col + i, _rk(r.u32(6 + 6 * i)));
        }
    }
  }
  final lines = rows.values
      .map((r) => _clean(r.join('\t')))
      .where((s) => s.isNotEmpty)
      .toList();
  return lines.isEmpty && name.isNotEmpty ? [name] : lines;
}

String _number(num value) {
  if (!value.isFinite) return '';
  return value.abs() < 1e15 && value == value.toInt()
      ? value.toInt().toString()
      : value.toString();
}

String _rk(int bits) {
  final number = bits & 2 != 0
      ? bits.toSigned(32) >> 2
      : (ByteData(
          8,
        )..setUint32(4, bits & ~3, Endian.little)).getFloat64(0, Endian.little);
  return _number(bits & 1 == 0 ? number : number / 100);
}

// MS-PPT: resolve the document through the last UserEditAtom, then read
// SlideListWithText instance 0 only. Instances 1/2 are masters and notes.
List<String> _slide(_Compound doc) {
  final user = doc.stream('Current User', limit: 4096);
  if (user == null || user.u16(2) != 0xff6 || user.u32(12) != 0xe391c05f) {
    return [];
  }
  final data = doc.stream('PowerPoint Document');
  if (data == null) return [];
  final edit = user.u32(16);
  _check(data.u16(edit + 2) == 0xff5);
  final docId = data.u32(edit + 24);
  final directory = data.u32(edit + 20);
  _check(data.u16(directory + 2) == 0x1772);
  final index = data.part(directory + 8, data.u32(directory + 4));
  int? offset;
  for (int pos = 0; pos < index.lengthInBytes;) {
    final id = index.u32(pos) & 0xfffff;
    final count = index.u32(pos) >> 20;
    _check(count > 0 && pos + 4 + count * 4 <= index.lengthInBytes);
    if (docId >= id && docId < id + count) {
      offset = index.u32(pos + 4 + 4 * (docId - id));
      break;
    }
    pos += 4 + 4 * count;
  }
  if (offset == null || data.u16(offset + 2) != 0x3e8) return [];

  Iterable<ByteData> children(int parent) sync* {
    final end = parent + 8 + data.u32(parent + 4);
    _check(end <= data.lengthInBytes);
    for (int pos = parent + 8, i = 0; pos + 8 <= end && i < 4096; i++) {
      final length = 8 + data.u32(pos + 4);
      _check(pos + length <= end);
      yield data.part(pos, length);
      pos += length;
    }
  }

  final lines = <String>[];
  for (final list in children(offset)) {
    if (list.u16(2) != 0xff0 || list.u16(0) >> 4 != 0) continue;
    bool first = false;
    for (final atom in children(list.offsetInBytes - data.offsetInBytes)) {
      final type = atom.u16(2);
      if (type == 0x3f3) {
        if (first) break;
        first = true;
      } else if (first && (type == 0xfa0 || type == 0xfa8)) {
        final wide = type == 0xfa0;
        final length = math.min(atom.u32(4) ~/ (wide ? 2 : 1), 1024);
        lines.addAll(_lines(atom.text(8, length, wide)));
        if (lines.length >= 6) break;
      }
    }
    break;
  }
  return lines.take(6).toList();
}
