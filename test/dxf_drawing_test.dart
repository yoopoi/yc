import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:sync_everything/viewers/documents/documents.dart';

Future<void> _open(WidgetTester tester, String body) async {
  final data = utf8.encode(
    '0\nSECTION\n2\nENTITIES\n$body'
    '0\nENDSEC\n0\nEOF\n',
  );
  await tester.pumpWidget(
    CupertinoApp(
      home: Center(
        child: SizedBox(
          width: 320,
          height: 336,
          child: DocumentView(name: '图纸.DXF', bytes: data),
        ),
      ),
    ),
  );
  for (
    int i = 0;
    i < 100 && find.byType(InteractiveViewer).evaluate().isEmpty;
    i++
  ) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(find.byType(InteractiveViewer), findsOneWidget);
}

int _calls(WidgetTester tester, Symbol method, {bool text = false}) {
  final surfaces = find.descendant(
    of: find.byType(InteractiveViewer),
    matching: find.byType(CustomPaint),
  );
  final paint = tester.widget<CustomPaint>(
    text ? surfaces.last : surfaces.first,
  );
  final canvas = TestRecordingCanvas();
  paint.painter!.paint(canvas, const Size(320, 240));
  return canvas.invocations
      .where((entry) => entry.invocation.memberName == method)
      .length;
}

void main() {
  const line = '0\nLINE\n8\nA\n10\n0\n20\n0\n11\n100\n21\n100\n';
  testWidgets('dense DXF geometry uses batches and preserves layer filtering', (
    tester,
  ) async {
    await _open(
      tester,
      line * 11000 + '0\nCIRCLE\n8\nB\n10\n0\n20\n0\n40\n2\n',
    );
    expect(find.textContaining('11001 图元'), findsOneWidget);
    final count = _calls(tester, #drawPath);
    expect(count, inInclusiveRange(2, 32));
    await tester.tap(find.text('B'));
    await tester.pumpAndSettle();
    expect(_calls(tester, #drawPath), 1);
    await tester.tap(find.text('全部图层'));
    await tester.pumpAndSettle();
    expect(_calls(tester, #drawPath), count);
  });

  testWidgets('DXF avoids overlaid labels and reveals details when zoomed', (
    tester,
  ) async {
    final repeated = '0\nTEXT\n8\nB\n10\n50\n20\n50\n1\nX\n' * 1500;
    const detail = '0\nTEXT\n8\nB\n10\n56\n20\n50\n1\nY\n';
    await _open(tester, '$line$repeated$detail');
    int labels() => _calls(tester, #drawParagraph, text: true);
    expect(labels(), 1);
    for (int i = 0; i < 3; i++) {
      await tester.tap(find.byIcon(LucideIcons.plus));
      await tester.pumpAndSettle();
    }
    expect(labels(), 2);
    await tester.tap(find.byIcon(LucideIcons.maximize));
    await tester.pumpAndSettle();
    expect(labels(), 1);
    await tester.tap(find.text('A'));
    await tester.pumpAndSettle();
    expect(labels(), 0);
  });
}
