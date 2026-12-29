import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/engine/legacy_cover.dart';

extension on ByteData {
  void word(int at, int value) => setUint16(at, value, Endian.little);
  void dword(int at, int value) => setUint32(at, value, Endian.little);
  void text(int at, String value) {
    for (var i = 0; i < value.length; i++) {
      word(at + i * 2, value.codeUnitAt(i));
    }
  }

  void ascii(int at, String value) {
    for (var i = 0; i < value.length; i++) {
      setUint8(at + i, value.codeUnitAt(i));
    }
  }
}

// One FAT sector, directory, mini FAT, 512-byte mini stream and optional
// regular streams. All fixtures are generated, no Office installation needed.
Uint8List _compound(Map<String, ByteData> streams) {
  const end = 0xfffffffe;
  final d = ByteData(512 * (5 + streams.length * 8))
    ..dword(0, 0xe011cfd0)
    ..dword(4, 0xe11ab1a1)
    ..word(26, 3)
    ..word(28, 0xfffe)
    ..word(30, 9)
    ..word(32, 6)
    ..dword(44, 1)
    ..dword(48, 1)
    ..dword(56, 4096)
    ..dword(60, 2)
    ..dword(64, 1)
    ..dword(68, end)
    ..dword(512, 0xfffffffd)
    ..dword(516, end)
    ..dword(520, end)
    ..dword(524, end);
  final bytes = d.buffer.asUint8List();
  void entry(int id, String name, int start, int size) {
    final p = 1024 + id * 128;
    d
      ..text(p, name)
      ..word(p + 64, (name.length + 1) * 2)
      ..setUint8(p + 66, id == 0 ? 5 : 2)
      ..dword(p + 68, 0xffffffff)
      ..dword(p + 72, id != 0 && id < streams.length ? id + 1 : 0xffffffff)
      ..dword(p + 76, id == 0 ? 1 : 0xffffffff)
      ..dword(p + 116, start)
      ..dword(p + 120, size);
  }

  entry(0, 'Root Entry', 3, 512);
  int id = 1, mini = 0, sector = 4;
  streams.forEach((name, data) {
    final size = data.lengthInBytes;
    final small = size < 4096;
    final start = small ? mini : sector;
    final pos = small ? 2048 + mini * 64 : (sector + 1) * 512;
    entry(id++, name, start, size);
    bytes.setRange(pos, pos + size, Uint8List.sublistView(data));
    final step = small ? 64 : 512;
    for (int i = 0; i < size; i += step) {
      final index = small ? mini++ : sector++;
      d.dword(
        (small ? 1536 : 512) + 4 * index,
        i + step < size ? index + 1 : end,
      );
    }
  });
  return bytes;
}

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('cover-'));
  tearDown(() => tmp.deleteSync(recursive: true));
  Map<String, dynamic> preview(Uint8List bytes, String kind) {
    final file = File('${tmp.path}/sample')..writeAsBytesSync(bytes);
    return legacyCover(file.path, kind);
  }

  test('Word follows compressed and Unicode pieces, excludes annotations', () {
    const first = 'Hello\r';
    final body = '章节\r${'a' * 79}😀\r二\r三\r四\r五\r六\r';
    final mainLength = first.length + body.length;
    final word = ByteData(4096)
      ..word(0, 0xa5ec)
      ..word(2, 0xc1)
      ..word(10, 0x200)
      ..dword(76, mainLength)
      ..dword(422, 33)
      ..ascii(2048, first)
      ..text(2100, '${body}Private');
    final table = ByteData(33)
      ..setUint8(0, 2)
      ..dword(1, 28)
      ..dword(9, first.length)
      ..dword(13, mainLength + 7)
      ..dword(19, 0x40001000)
      ..dword(27, 2100);
    final bytes = _compound({'WordDocument': word, '1Table': table});
    expect(preview(bytes, 'word')['lines'], [
      'Hello',
      '章节',
      'a' * 79,
      '二',
      '三',
      '四',
    ]);
  });

  test(
    'XLS uses visible worksheet, referenced strings and compact numbers',
    () {
      final book = ByteData(4096)
        ..word(0, 0x0809)
        ..word(2, 4)
        ..word(4, 0x600)
        ..word(6, 5)
        ..word(8, 0x85)
        ..word(10, 9)
        ..dword(12, 256)
        ..word(16, 1)
        ..word(21, 0x85)
        ..word(23, 9)
        ..dword(25, 128)
        ..setUint8(31, 1)
        ..ascii(33, 'A')
        ..word(34, 0xfc)
        ..word(36, 25)
        ..dword(42, 2)
        ..word(46, 7)
        ..ascii(49, 'Private')
        ..word(56, 2)
        ..setUint8(58, 1)
        ..text(59, '金额')
        ..word(63, 0x0a)
        ..word(128, 0x0809)
        ..word(130, 4)
        ..word(132, 0x600)
        ..word(134, 0x10)
        ..word(136, 0xfd)
        ..word(138, 10)
        ..dword(146, 1)
        ..word(150, 0x27e)
        ..word(152, 10)
        ..word(156, 1)
        ..dword(160, 1250 * 4 + 3)
        ..word(164, 0x0a);
      expect(preview(_compound({'Workbook': book}), 'sheet')['lines'], [
        '金额\t12.5',
      ]);
    },
  );

  test('PPT resolves the current slide list and stops at slide two', () {
    final user = ByteData(64)
      ..word(2, 0xff6)
      ..dword(12, 0xe391c05f)
      ..dword(16, 300);
    final deck = ByteData(4096)
      ..word(302, 0xff5)
      ..dword(320, 240)
      ..dword(324, 1)
      ..word(242, 0x1772)
      ..dword(244, 8)
      ..dword(248, 0x100001)
      ..dword(252, 32)
      ..word(34, 0x3e8)
      ..dword(36, 64)
      ..word(42, 0xff0)
      ..dword(44, 56)
      ..word(50, 0x3f3)
      ..dword(52, 4)
      ..word(62, 0xfa0)
      ..dword(64, 4)
      ..text(68, '封面')
      ..word(74, 0xfa8)
      ..dword(76, 4)
      ..ascii(80, '2026')
      ..word(86, 0x3f3)
      ..word(94, 0xfa8)
      ..dword(96, 4)
      ..ascii(100, 'next');
    final streams = {'Current User': user, 'PowerPoint Document': deck};
    expect(preview(_compound(streams), 'slide')['lines'], ['封面', '2026']);
    user.dword(12, 0xf3d1c4df);
    expect(preview(_compound(streams), 'slide'), isEmpty);
  });

  test('SummaryInformation title and subject work across mini sectors', () {
    final summary = ByteData(160)
      ..word(0, 0xfffe)
      ..dword(24, 1)
      ..dword(44, 48)
      ..dword(48, 112)
      ..dword(52, 2)
      ..dword(56, 2)
      ..dword(60, 24)
      ..dword(64, 3)
      ..dword(68, 48)
      ..dword(72, 31)
      ..dword(76, 5)
      ..text(80, '年度报告')
      ..dword(96, 30)
      ..dword(100, 5)
      ..ascii(104, 'Test');
    final bytes = _compound({'\x05SummaryInformation': summary});
    expect(preview(bytes, 'word')['lines'], ['年度报告', 'Test']);
    ByteData.sublistView(bytes).dword(1536, 0); // cyclic mini FAT
    expect(preview(bytes, 'word'), isEmpty);
  });

  test('Malformed lengths, cycles and non-CFB files fail closed', () {
    final bytes = _compound({'WordDocument': ByteData(4096)});
    final d = ByteData.sublistView(bytes)..dword(516, 1);
    expect(preview(bytes, 'word'), isEmpty);
    d
      ..dword(516, 0xfffffffe)
      ..dword(44, 0xffffffff);
    expect(preview(bytes, 'word'), isEmpty);
    expect(preview(Uint8List(10), 'sheet'), isEmpty);
    expect(legacyCover('${tmp.path}/missing', 'slide'), isEmpty);
  });
}
