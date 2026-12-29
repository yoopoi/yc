import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/viewers/media/raw_preview.dart';

List<int> _u16(int value) => [value >> 8, value & 0xff];
List<int> _segment(int code, List<int> data) => [
  0xff,
  code,
  ..._u16(data.length + 2),
  ...data,
];

// A tiny, decodable JPEG encoder for flat gray fixtures. Each
// 8x8 block has zero DC difference and no non-zero AC coefficients. The
// Huffman tables encode each of those symbols as a single zero bit.
Uint8List _jpeg(
  int width,
  int height, {
  List<int> metadata = const [],
  bool progressive = false,
  bool color = false,
}) {
  final channels = color ? 3 : 1;
  final blocks = ((width + 7) ~/ 8) * ((height + 7) ~/ 8) * channels;
  List<int> scan(int from, int through, int bits) => [
    ..._segment(0xda, [
      channels,
      for (var i = 1; i <= channels; i++) ...[i, 0],
      from,
      through,
      0,
    ]),
    ...Uint8List(bits ~/ 8),
    if (bits % 8 != 0) (1 << (8 - bits % 8)) - 1,
  ];
  return Uint8List.fromList([
    0xff,
    0xd8,
    if (metadata.isNotEmpty) ..._segment(0xe1, metadata),
    ..._segment(0xdb, [0, ...List.filled(64, 1)]),
    ..._segment(progressive ? 0xc2 : 0xc0, [
      8,
      ..._u16(height),
      ..._u16(width),
      channels,
      for (var i = 1; i <= channels; i++) ...[i, 0x11, 0],
    ]),
    for (final table in [0, 0x10])
      ..._segment(0xc4, [table, 1, ...List.filled(15, 0), 0]),
    if (progressive) ...[
      ...scan(0, 0, blocks),
      ...scan(1, 63, blocks),
    ] else
      ...scan(0, 63, blocks * 2),
    0xff,
    0xd9,
  ]);
}

Future<void> _checkDecode(Uint8List bytes, int width, int height) async {
  final codec = await ui.instantiateImageCodec(bytes);
  try {
    final frame = await codec.getNextFrame();
    try {
      expect(frame.image.width, width);
      expect(frame.image.height, height);
    } finally {
      frame.image.dispose();
    }
  } finally {
    codec.dispose();
  }
}

void main() {
  late Directory root;
  File raw(String extension) => File(p.join(root.path, '照片.$extension'));

  setUp(() async {
    root = await Directory.systemTemp.createTemp('syncdesk-raw-');
  });
  tearDown(() async {
    final path = await root.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), path) &&
        p.basename(path).startsWith('syncdesk-raw-')) {
      await root.delete(recursive: true);
    }
  });

  test(
    'larger dimensions win over a larger metadata-padded thumbnail',
    () async {
      final thumb = _jpeg(160, 120, metadata: Uint8List(32000));
      final main = _jpeg(1600, 1200, color: true);
      expect(thumb.length, greaterThan(main.length));
      for (final ext in ['DNG', 'NEF', 'ARW', 'CR2', 'RW2', 'CR3']) {
        // Container signatures + representative contiguous preview streams.
        final file = await raw(ext).writeAsBytes([
          ...switch (ext) {
            'CR3' => [0, 0, 0, 16, ...'ftypcrx '.codeUnits],
            'RW2' => [73, 73, 85, 0],
            'NEF' => [77, 77, 0, 42],
            _ => [73, 73, 42, 0],
          },
          ...thumb,
          0,
          42,
          255,
          ...main,
          ...thumb,
          17,
          54,
        ]);
        final result = await embeddedRawPreview(file);
        expect(result, orderedEquals(main), reason: ext);
        if (ext == 'DNG') await _checkDecode(result!, 1600, 1200);
      }
    },
  );

  test('a corrupt frame cannot out-rank a valid smaller image', () async {
    final tooShort = _jpeg(8, 8);
    final pos = tooShort.indexOf(0xc0);
    tooShort.setAll(pos + 4, [..._u16(8000), ..._u16(12000)]);
    final badTable = _jpeg(2048, 1024);
    badTable[badTable.indexOf(0xdb) + 3] = 3;
    final fallback = _jpeg(800, 600);
    final file = await raw(
      'NEF',
    ).writeAsBytes([...tooShort, ...badTable, ...fallback]);
    expect(await embeddedRawPreview(file), orderedEquals(fallback));
  });

  test('progressive RAF retains the outer APP1 and all scans', () async {
    final thumb = _jpeg(80, 60);
    final preview = _jpeg(
      900,
      600,
      progressive: true,
      metadata: [...'Exif'.codeUnits, 0, 0, ...thumb],
    );
    final header = Uint8List(128)..setAll(0, 'FUJIFILMCCD-RAW '.codeUnits);
    ByteData.sublistView(header)
      ..setUint32(84, header.length)
      ..setUint32(88, preview.length);
    final file = await raw('RAF').writeAsBytes([...header, ...preview, 1, 2]);
    final result = await embeddedRawPreview(file);
    expect(result, orderedEquals(preview));
    await _checkDecode(result!, 900, 600);
  });

  test('SOI crossing a page and a multi-page image are preserved', () async {
    final preview = _jpeg(9000, 8000);
    expect(preview.length, greaterThan(256 << 10));
    final file = raw('DNG');
    final out = file.openWrite();
    out.add(Uint8List((256 << 10) - 1));
    out.add(preview);
    out.add([0xff, 0xd8]);
    await out.close();
    expect(await embeddedRawPreview(file), orderedEquals(preview));
  });

  test(
    'broken markers and lossless sensor streams do not mask a preview',
    () async {
      final lossless = _jpeg(2048, 2048);
      lossless[lossless.indexOf(0xc0)] = 0xc3;
      final truncated = _jpeg(2800, 1400);
      final fallback = _jpeg(320, 240);
      final file = await raw('CR2').writeAsBytes([
        ...lossless,
        0xff,
        0xd8,
        0xff,
        0xe1,
        0,
        1,
        ...truncated.take(truncated.length - 2),
        ...fallback,
        0xff,
        0xd8,
        0xff,
        0xe2,
        0xff,
        0xff,
      ]);
      expect(await embeddedRawPreview(file), orderedEquals(fallback));
    },
  );

  test('stuffed FF and restart markers do not end the scan', () async {
    final image = _jpeg(100, 100);
    final preview = [
      ...image.take(image.length - 2),
      0xff,
      0,
      0xd9,
      0xff,
      0xd2,
      1,
      2,
      0xff,
      0xd9,
    ];
    final file = await raw('ARW').writeAsBytes([0, ...preview, 99]);
    expect(await embeddedRawPreview(file), orderedEquals(preview));
  });

  test('missing, empty and truncated files return no preview', () async {
    final file = raw('RW2');
    expect(await embeddedRawPreview(file), isNull);
    final jpeg = _jpeg(160, 120);
    for (final data in [
      <int>[],
      [0xff, 0xd8, 0xff, 0xd9],
      [0xff, 0xd8, 0xff, 0xe1, 0, 2, 0xff],
      jpeg.sublist(0, jpeg.length - 1),
      Uint8List(1024)..fillRange(0, 1024, 255),
    ]) {
      await file.writeAsBytes(data);
      expect(await embeddedRawPreview(file), isNull);
    }
  });
}
