import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:sync_everything/viewers/documents/documents.dart';
import 'package:sync_everything/viewers/documents/preview.dart';

Uint8List package(Map<String, String> parts) {
  final archive = Archive();
  parts.forEach(
    (path, text) => archive.addFile(ArchiveFile.string(path, text)),
  );
  return ZipEncoder().encodeBytes(archive);
}

final workbook = package({
  'xl/workbook.xml':
      '<workbook xmlns:r="rel"><sheets><sheet name="一月" r:id="a"/><sheet name="二月" r:id="b"/></sheets></workbook>',
  'xl/_rels/workbook.xml.rels':
      '<Relationships><Relationship Id="a" Target="worksheets/sheet2.xml"/><Relationship Id="b" Target="/xl/worksheets/sheet1.xml"/></Relationships>',
  'xl/worksheets/sheet2.xml':
      '<worksheet><row r="3"><c r="A3" t="s"><v>0</v></c><c r="C3"><f>2+3</f><v>5</v></c></row></worksheet>',
  'xl/worksheets/sheet1.xml':
      '<worksheet><row><c r="B1" t="inlineStr"><is><t>合计</t></is></c></row></worksheet>',
  'xl/sharedStrings.xml': '<sst><si><r><t>成本</t></r><r><t>表</t></r></si></sst>',
});

final slides = package({
  'ppt/presentation.xml':
      '<presentation xmlns:r="urn:rel"><sldIdLst><sldId r:id="second"/><sldId r:id="first"/></sldIdLst></presentation>',
  'ppt/_rels/presentation.xml.rels':
      '<Relationships><Relationship Id="first" Target="slides/slide1.xml"/><Relationship Id="second" Target="slides/slide2.xml"/></Relationships>',
  for (int i = 1; i <= 2; i++)
    'ppt/slides/slide$i.xml':
        '<sld><spTree><sp><p><t>Slide $i</t></p></sp></spTree></sld>',
});

const dxf =
    '0\nSECTION\n2\nENTITIES\n0\nLINE\n8\nwalls\n10\n1\n20\n2\n11\n3\n21\n4\n0\nCIRCLE\n10\n0\n20\n0\n40\n5\n0\nENDSEC\n0\nEOF';

Future<void> show(WidgetTester tester, String file, Uint8List bytes) async {
  await tester.pumpWidget(
    CupertinoApp(
      home: Center(
        child: SizedBox(
          width: 345,
          height: 470,
          child: DocumentView(name: file, bytes: bytes),
        ),
      ),
    ),
  );
  for (
    int i = 0;
    i < 100 && find.byType(CupertinoActivityIndicator).evaluate().isNotEmpty;
    i++
  ) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump();
  }
  expect(find.byType(CupertinoActivityIndicator), findsNothing);
}

void main() {
  test(
    'read only APK metadata over byte ranges with bounded payload',
    () async {
      final archive = Archive()
        ..addFile(
          ArchiveFile.string(
            'AndroidManifest.xml',
            '<manifest package="demo.test"/>',
          ),
        )
        ..addFile(
          ArchiveFile.noCompress(
            'lib/arm64-v8a/lib.so',
            1 << 20,
            Uint8List(1 << 20),
          ),
        );
      final data = ZipEncoder().encodeBytes(archive);
      int received = 0;
      final result = await readApk(data.length, (start, end) async {
        received += end - start;
        return Uint8List.sublistView(data, start, end);
      });
      expect(result.fields['包名'], 'demo.test');
      expect(result.fields['原生架构'], 'arm64-v8a');
      expect(received, lessThan(70000));
    },
  );

  const installedApk = String.fromEnvironment('PREVIEW_TEST_APK');
  if (installedApk.isNotEmpty) {
    test('read real compiled Android binary XML', () async {
      final file = await File(installedApk).open();
      addTearDown(file.close);
      final size = await file.length();
      int received = 0;
      final apk = await readApk(size, (start, end) async {
        received += end - start;
        await file.setPosition(start);
        return file.read(end - start);
      });
      expect(apk.fields['包名'], 'dev.syncdesk.sync_everything');
      expect(apk.permissions, contains('android.permission.INTERNET'));
      expect(received, lessThan(size ~/ 10));
    });
  }
  test('case-insensitive code detection and Markdown AST', () {
    for (final name in [
      'app.PY',
      'page.JSX',
      'main.rs',
      'build.gradle',
      'src/Makefile',
      'source.CS',
      'report.MD',
    ]) {
      expect(supportsDocument(name), isTrue, reason: name);
    }
    expect(supportsDocument('file.exe'), isFalse);
    final result =
        parseDocument(('r.md', utf8.encode('# 标题\n\n**body**'))) as TextPreview;
    expect(result.markdown!.first.textContent, '标题');
    expect(result.lines.last, '**body**');
  });

  test('UTF-16 and bounded text preview', () {
    final result =
        parseDocument(('r.txt', Uint8List.fromList([255, 254, 0x2d, 0x4e])))
            as TextPreview;
    expect(result.lines, ['中']);
    expect(
      (parseDocument(('a.js', utf8.encode('a' * 9000))) as TextPreview)
          .truncated,
      isTrue,
    );
  });

  test('Word handles headings, rich runs, tables and XML escapes', () {
    final bytes = package({
      'word/document.xml':
          '<w:document xmlns:w="word"><w:body>'
          '<w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>A &amp; B</w:t></w:r><w:r><w:t> 文件</w:t></w:r></w:p>'
          '<w:tbl><w:tr><w:tc><w:p><w:r><w:t>表格</w:t></w:r></w:p></w:tc></w:tr></w:tbl>'
          '</w:body></w:document>',
    });
    final pages = parseDocument(('f.docx', bytes)) as Pages;
    expect(pages.pages.single.first.level, 1);
    expect(pages.pages.single.first.text, 'A & B 文件');
    expect(pages.pages.single.last.text, '表格');
  });

  test(
    'worksheet order, sparse columns, shared strings, formula and cache',
    () {
      final sheets =
          (parseDocument(('book.xlsx', workbook)) as Workbook).sheets;
      expect(sheets.first.columns, 3);
      expect(sheets.first.rows.first.number, 3);
      expect(sheets.first.rows.first.cells[0]?.value, '成本表');
      expect(sheets.first.rows.first.cells[2], (value: '5', formula: '2+3'));
      expect(sheets.last.rows.first.cells[1]?.value, '合计');
      expect(columnName(26), 'AA');
    },
  );

  test('slides follow relationship IDs instead of physical entry order', () {
    final presentation = parseDocument(('slides.pptx', slides)) as Pages;
    expect(presentation.pages.map((p) => p.first.text), ['Slide 2', 'Slide 1']);
  });

  test('APK manifest and native ABI information', () {
    final archive = package({
      'AndroidManifest.xml':
          '<manifest xmlns:android="urn:android" package="com.app" android:versionName="1.0"><uses-permission android:name="android.permission.CAMERA"/></manifest>',
      'lib/arm64-v8a/lib.so': 'native',
    });
    final result = parseDocument(('app.apk', archive)) as ApkInfo;
    expect(result.fields['包名'], 'com.app');
    expect(result.fields['原生架构'], 'arm64-v8a');
    expect(result.permissions, contains('android.permission.CAMERA'));
  });

  test('CAD geometry and DWG thumbnail detection', () {
    final drawing = parseDocument(('line.dxf', utf8.encode(dxf))) as Drawing;
    expect(drawing.entities.first.layer, 'walls');
    expect(drawing.entities.first.points.last.y, 4);
    expect(drawing.entities.last.radius, 5);
    final bytes = Uint8List(160)..setRange(0, 6, ascii.encode('AC1027'));
    final view = ByteData.sublistView(bytes)
      ..setUint32(13, 32, Endian.little)
      ..setUint16(32, 0x1f25)
      ..setUint8(52, 1)
      ..setUint8(53, 2)
      ..setUint32(54, 80, Endian.little)
      ..setUint32(58, 44, Endian.little)
      ..setUint32(80, 40, Endian.little)
      ..setUint32(84, 1, Endian.little)
      ..setUint32(88, 1, Endian.little)
      ..setUint16(94, 24, Endian.little);
    final dwg =
        parseDocument(('line.dwg', view.buffer.asUint8List())) as DwgPreview;
    expect(dwg.image!.take(2), [66, 77]);
  });

  test('malformed, empty and unsupported documents fail visibly', () {
    for (final name in [
      'app.apk',
      'a.dwg',
      'b.docx',
      'c.xlsx',
      'd.pptx',
      'e.dxf',
    ]) {
      expect(
        parseDocument((name, utf8.encode('broken'))),
        isA<PreviewMessage>(),
      );
    }
    final xml = package({'word/document.xml': '<!DOCTYPE a><a />'});
    expect(parseDocument(('a.docx', xml)), isA<PreviewMessage>());
    expect(parseDocument(('a.md', Uint8List(0))), isA<PreviewMessage>());
  });

  testWidgets('code search steps between matches on a narrow screen', (
    tester,
  ) async {
    await show(
      tester,
      'sample.py',
      utf8.encode("print('hi')\n# Hello\nprint(2)"),
    );
    await tester.tap(find.byIcon(LucideIcons.search));
    await tester.pump();
    await tester.enterText(find.byType(EditableText), 'PRINT');
    await tester.pump();
    expect(find.text('1/2'), findsOneWidget);
    await tester.tap(find.byIcon(LucideIcons.chevronDown));
    await tester.pump();
    expect(find.text('2/2'), findsOneWidget);
  });

  testWidgets(
    'Markdown renders and switches to source without loading images',
    (tester) async {
      await show(
        tester,
        'test.md',
        utf8.encode('# Title\n\n![alt](https://example.invalid/avatar)'),
      );
      expect(find.text('Title', findRichText: true), findsOneWidget);
      expect(find.byType(Image), findsNothing);
      await tester.tap(find.byIcon(LucideIcons.code));
      await tester.pump();
      expect(find.text('# Title', findRichText: true), findsOneWidget);
    },
  );

  testWidgets('tab switches worksheets, page controls switch slides', (
    tester,
  ) async {
    await show(tester, 'a.xlsx', workbook);
    await tester.tap(find.text('二月'));
    await tester.pump();
    expect(find.text('合计'), findsOneWidget);
    await show(tester, 'b.pptx', slides);
    expect(find.text('Slide 2'), findsOneWidget);
    await tester.tap(find.byIcon(LucideIcons.chevronRight));
    await tester.pumpAndSettle();
    expect(find.text('Slide 1'), findsOneWidget);
  });
}
