import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/viewers/documents/preview.dart';

const _section = '0\nSECTION\n2\nENTITIES\n';
const _line = '0\nLINE\n8\nA\n10\n1.5\n20\n0\n11\n4.5\n21\n6\n';
const _end = '0\nENDSEC\n0\nEOF';

void main() {
  test('large DXF over 8 MiB and over 450k groups keeps the final entity', () {
    // A complete drawing, with a large BLOCKS section and model space at
    // the end. The old parser rejected both the size and the group count.
    const blockItem =
        '0\nLINE\n8\nWall\n10\n1.2345678901\n20\n2.2345678901\n'
        '11\n3.2345678901\n21\n4.2345678901\n';
    final bytes = utf8.encode(
      '0\nSECTION\n2\nBLOCKS\n0\nBLOCK\n2\nBig\n'
      '${blockItem * 115000}'
      '0\nENDBLK\n0\nENDSEC\n$_section$_line$_end',
    );
    expect(bytes.length, greaterThan(8 << 20));
    final parser = DxfParser();
    for (int start = 0; start < bytes.length; start += 65537) {
      parser.add(
        Uint8List.sublistView(
          bytes,
          start,
          (start + 65537).clamp(0, bytes.length),
        ),
      );
    }
    for (final result in [
      parser.finish(),
      parseDocument(('sample.DXF', bytes)) as Drawing,
    ]) {
      expect(result.entities.single.layer, 'A');
      expect(result.entities.single.points.last.y, 6);
      expect(result.skipped, 0);
    }
  });

  test('label budget skips excess labels without hiding later lines', () {
    final parser = DxfParser()..add(utf8.encode(_section));
    final labels = utf8.encode('0\nTEXT\n1\n标注\n' * 1000);
    for (int i = 0; i < 21; i++) {
      parser.add(labels);
    }
    parser.add(utf8.encode('$_line$_end'));
    final drawing = parser.finish();
    expect(drawing.entities.length, 20001);
    expect(drawing.entities.last.points.last.y, 6);
    expect(drawing.skipped, 1000);
  });

  test(
    'single-byte chunks support BOM, split CRLF, Unicode and no final newline',
    () {
      final parser = DxfParser();
      const content =
          '\uFEFF$_section'
          '0\nLWPOLYLINE\n8\n轮廓线\n70\n1\n10\n1\n20\n2\n10\n3\n20\n4\n'
          '0\nMTEXT\n1\n测试\\P文档\n8\n标注\n'
          '0\nARC\n10\n1\n20\n2\n40\n5\n50\n270\n51\n0\n$_end';
      for (final byte in utf8.encode(content.replaceAll('\n', '\r\n'))) {
        parser.add(Uint8List.fromList([byte]));
      }
      final drawing = parser.finish();
      expect(drawing.layers, containsAll(['轮廓线', '标注', '0']));
      expect(drawing.entities.first.points.length, 3);
      expect(
        drawing.entities.first.points.first,
        drawing.entities.first.points.last,
      );
      expect(drawing.entities[1].label, '测试\n文档');
      expect(drawing.entities.last.sweep, closeTo(1.5708, 0.0001));
      expect(parser.finish().entities.length, 3);
    },
  );

  test(
    'no 40k cap, and unsupported or invalid geometry is explicitly counted',
    () {
      final parser = DxfParser()..add(utf8.encode(_section));
      final block = utf8.encode(_line * 1000);
      for (int i = 0; i < 41; i++) {
        parser.add(block);
      }
      parser.add(
        utf8.encode('0\nSPLINE\n8\nOther\n0\nLINE\n10\nNaN\n20\n1\n$_end'),
      );
      final drawing = parser.finish();
      expect(drawing.entities.length, 41000);
      expect(drawing.skipped, 2);
      expect(drawing.layers, {'A'});
    },
  );

  test(
    'unbounded ignored records do not buffer, retained lines are bounded',
    () {
      final parser = DxfParser()
        ..add(utf8.encode('0\nSECTION\n2\nHEADER\n999\n'));
      final comment = utf8.encode('x' * 65536);
      parser.add(comment);
      parser.add(utf8.encode('\r0\rENDSEC\r$_section$_line$_end'));
      expect(parser.finish().entities.length, 1);
      final unsafe = DxfParser()
        ..add(
          utf8.encode(
            '$_section'
            '0\nTEXT\n1\n',
          ),
        );
      expect(() => unsafe.add(comment), throwsFormatException);
    },
  );

  test(
    'binary DXF and malformed groups cannot be mistaken for valid drawings',
    () {
      for (final invalid in [
        'AutoCAD Binary DXF\r\n\x1a\x00',
        '0\nSECT\x00ION',
        '$_section$_line'
            '11\n',
      ]) {
        expect(
          () => (DxfParser()..add(utf8.encode(invalid))).finish(),
          throwsFormatException,
        );
      }
    },
  );
}
