import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sync_everything/viewers/documents/documents.dart';
import 'package:sync_everything/viewers/documents/preview.dart';

Future<void> _show(WidgetTester t, DocumentView view) async {
  await t.pumpWidget(
    CupertinoApp(
      home: Center(child: SizedBox(width: 320, height: 420, child: view)),
    ),
  );
  for (
    var i = 0;
    i < 120 && find.byType(CupertinoActivityIndicator).evaluate().isNotEmpty;
    i++
  ) {
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await t.pump();
  }
  expect(find.byType(CupertinoActivityIndicator), findsNothing);
  await t.pumpAndSettle();
  expect(t.takeException(), isNull);
}

void main() {
  test('unknown names use plain text for UTF-8 and BOM-marked UTF-16', () {
    for (final name in ['无扩展名', 'data.random', '.custom']) {
      final text =
          parseDocument((name, utf8.encode('你好\tSyncDesk\n文件 2')))
              as TextPreview;
      expect(text.language, 'plaintext');
      expect(text.truncated, isFalse);
      expect(text.lines, ['你好\tSyncDesk', '文件 2']);
      expect(text.markdown, isNull);
      final bom = Uint8List.fromList([0xff, 0xfe, 0x2d, 0x4e]);
      expect((parseDocument((name, bom)) as TextPreview).lines, ['中']);
    }
    expect(parseDocument(('empty', Uint8List(0))), isA<PreviewMessage>());
  });

  test('malformed encoding or control bytes are displayed losslessly', () {
    for (final data in [
      [0, 1, 2],
      [0xff, 0x41],
      [0x41, 0x7f],
      [0x41, 0xf0, 0x9f],
      [0xfe, 0xff, 0xd8, 0],
      [0xff, 0xfe, 0x41],
    ]) {
      final raw =
          parseDocument(('data.bin', Uint8List.fromList(data)))
              as BinaryPreview;
      expect(raw.bytes, orderedEquals(data));
      expect(raw.totalBytes, data.length);
    }
  });

  test(
    'large unknown files retain at most 64 KiB, including backing buffers',
    () {
      final bytes = Uint8List(2 << 20);
      final raw = parseDocument(('unknown', bytes)) as BinaryPreview;
      expect(raw.bytes.length, 65536);
      expect(raw.bytes.buffer.lengthInBytes, 65536);
      expect(raw.totalBytes, bytes.length);
      expect(documentByteLimit('data.bin'), 65536);
      expect(canReadPrefix('data.bin'), isTrue);
      expect(canReadPrefix('data.docx'), isFalse);
      expect(documentByteLimit('data.py'), (2 << 20) + 1);
    },
  );

  test('a prefix splitting a UTF-8 character remains readable text', () {
    final text = 'a\n' * 32767 + '中';
    final prefix =
        parseDocument(('note.demo', utf8.encode(text))) as TextPreview;
    expect(prefix.truncated, isTrue);
    expect(prefix.lines, hasLength(32767));
    expect(prefix.lines.last, 'a');
    final utf16 = Uint8List.fromList([0xff, 0xfe, 65, 0, 0x3d, 0xd8]);
    final decoded = inspectPrefix((utf16, 8)) as TextPreview;
    expect(decoded.lines, ['A']);
    expect(decoded.truncated, isTrue);
  });

  testWidgets('unknown text opens the same searchable reader', (t) async {
    await _show(
      t,
      DocumentView(name: 'notes.custom', bytes: utf8.encode('文件备注')),
    );
    expect(find.text('文件备注', findRichText: true), findsOneWidget);
    expect(find.bySemanticsLabel('查找'), findsOneWidget);
  });

  testWidgets('a narrow screen can pan a lazy raw byte table horizontally', (
    t,
  ) async {
    final bytes = Uint8List.fromList([65, 66, 0, 0xff, 32, 0x7e, 0x7f, 67, 68]);
    await _show(t, DocumentView(name: 'file.bin', bytes: bytes));
    expect(find.textContaining('原始字节'), findsOneWidget);
    expect(find.text('偏移量'), findsOneWidget);
    expect(find.text('00000000'), findsOneWidget);
    expect(find.text('00000008'), findsOneWidget);
    expect(find.text('41 42 00 FF 20 7E 7F 43'), findsOneWidget);
    expect(find.text('AB.. ~.C'), findsOneWidget);
    final x = t.getTopLeft(find.text('ASCII')).dx;
    await t.drag(find.text('00000000'), const Offset(-245, 0));
    await t.pumpAndSettle();
    expect(t.getTopLeft(find.text('ASCII')).dx, lessThan(x));
    expect(t.takeException(), isNull);
  });

  testWidgets('a large remote attachment requests exactly the first 64 KiB', (
    t,
  ) async {
    final requests = <String?>[];
    await http.runWithClient(
      () async {
        await _show(
          t,
          const DocumentView.remote(
            name: 'backup.blob',
            url: 'http://127.0.0.1/preview',
            size: 4 << 30,
          ),
        );
        expect(requests, ['bytes=0-65535']);
        expect(find.textContaining('仅显示前 64 KiB'), findsOneWidget);
        expect(find.text('00000000'), findsOneWidget);
        expect(find.byType(Text).evaluate().length, lessThan(200));
      },
      () => MockClient((req) async {
        requests.add(req.headers['range']);
        return http.Response.bytes(
          Uint8List(65536),
          206,
          headers: {'Content-Range': 'bytes 0-65535/4294967296'},
        );
      }),
    );
  });
}
