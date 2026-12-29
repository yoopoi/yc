import 'dart:async';
import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/ui/kit.dart' as ui;
import 'package:sync_everything/viewers/pdf/pdf_reader.dart';

const _pixel =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';
typedef _Json = Map<String, dynamic>;

class _Server {
  final opens = <_Json>[], closes = <_Json>[], renders = <_Json>[];
  final thumbnails = <int>[];
  int count = 12;
  Completer<void>? opening, rendering, thumbnail;
  String? openError, pageError;
  Future<_Json> call(String op, _Json args) async {
    switch (op) {
      case 'pdfOpen':
        opens.add(args);
        final id = opens.length;
        await opening?.future;
        if (openError != null) throw FormatException(openError!);
        return {'pages': count, 'session': 'session$id'};
      case 'pdfPage':
        if (args['width'] == 240) {
          thumbnails.add(args['page']);
          await thumbnail?.future;
        } else {
          renders.add(args);
          await rendering?.future;
          if (pageError != null) throw FormatException(pageError!);
        }
        return {
          'width': 700,
          'height': 1000,
          'bytes': args['page'] == 0 ? base64Decode(_pixel) : _pixel,
        };
      case 'pdfClose':
        closes.add(args);
        return {};
      default:
        throw StateError('Unknown call $op');
    }
  }

  Iterable<int> get pages => renders.map((e) => e['page'] as int);
}

Future<void> _show(
  WidgetTester t,
  _Server server, {
  String url = 'a',
  double width = 320,
}) async {
  await t.pumpWidget(
    CupertinoApp(
      home: Center(
        child: SizedBox(
          width: width,
          height: 430,
          child: PdfReader(url: url, call: server.call),
        ),
      ),
    ),
  );
  await t.pump();
  await t.pump();
}

Future<void> _tap(WidgetTester t, String hint) async {
  await t.tap(find.byWidgetPredicate((w) => w is ui.Hit && w.hint == hint));
  await t.pump();
  await t.pump();
}

void main() {
  final pageImage = find.descendant(
    of: find.byType(InteractiveViewer),
    matching: find.byType(Image),
  );
  testWidgets(
    'reads only selected pages, accepts Android bytes and desktop base64, closes once',
    (t) async {
      final server = _Server();
      await _show(t, server);
      expect(server.opens.single['url'], 'a');
      expect(server.pages, [0]);
      expect(find.text('1 / 12'), findsOneWidget);
      expect(pageImage, findsOneWidget);
      await _tap(t, '下一页');
      expect(server.pages, [0, 1]);
      expect(find.text('2 / 12'), findsOneWidget);
      expect(pageImage, findsOneWidget);
      await _tap(t, '上一页');
      await _tap(t, '上一页');
      expect(server.pages, [0, 1, 0]);
      await t.pumpWidget(const SizedBox.shrink());
      expect(server.closes, [
        {'session': 'session1'},
      ]);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'page picker validates bounds, keyboard navigates and zoom requests sharper pages',
    (t) async {
      final server = _Server();
      await _show(t, server, width: 750);
      await t.tap(find.text('1 / 12'));
      await t.pumpAndSettle();
      await t.enterText(find.byType(CupertinoTextField), '13');
      await t.tap(find.text('跳转'));
      await t.pumpAndSettle();
      expect(find.byType(CupertinoTextField), findsOneWidget);
      expect(server.pages, [0]);
      await t.enterText(find.byType(CupertinoTextField), '7');
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pumpAndSettle();
      expect(find.text('7 / 12'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await t.pumpAndSettle();
      expect(server.pages, [0, 6, 7]);
      final initialWidth = server.renders.last['width'] as int;
      await _tap(t, '放大');
      expect(find.text('150%'), findsOneWidget);
      await t.pump(const Duration(milliseconds: 300));
      expect(server.pages, [0, 6, 7, 7]);
      expect(server.renders.last['width'], greaterThan(initialWidth));
      expect(server.renders.last['width'], lessThanOrEqualTo(3000));
      await _tap(t, '适应窗口');
      expect(find.text('100%'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.end);
      await t.pumpAndSettle();
      expect(find.text('12 / 12'), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'swipe flips only at fit zoom, narrow e-ink surface remains usable',
    (t) async {
      final old = ui.display.value;
      addTearDown(() => ui.display.value = old);
      ui.display.value = (eink: true, power: true);
      final server = _Server();
      await _show(t, server, width: 278);
      await t.drag(find.byType(InteractiveViewer), const Offset(-118, 0));
      await t.pumpAndSettle();
      expect(server.pages, [0, 1]);
      await _tap(t, '放大');
      await t.drag(find.byType(InteractiveViewer), const Offset(-120, 0));
      await t.pump(const Duration(milliseconds: 350));
      expect(server.pages.last, 1);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('native PDF errors are readable and retryable', (t) async {
    final server = _Server()..openError = 'PDF 已加密';
    await _show(t, server);
    expect(find.text('PDF 已加密'), findsOneWidget);
    server.openError = null;
    server.pageError = 'PDF 页面损坏';
    await t.tap(find.text('重试'));
    await t.pumpAndSettle();
    expect(find.text('PDF 页面损坏'), findsOneWidget);
    server.pageError = null;
    await t.tap(find.text('重试'));
    await t.pumpAndSettle();
    expect(server.pages, [0, 0]);
    expect(pageImage, findsOneWidget);
  });

  testWidgets(
    'late document opening is cancelled without affecting a newer document',
    (t) async {
      final pending = Completer<void>();
      final server = _Server()..opening = pending;
      await _show(t, server);
      expect(find.textContaining('正在打开 PDF'), findsOneWidget);
      final request = server.opens.single['request'];
      expect(request, isNotEmpty);
      server.opening = null;
      await _show(t, server, url: 'b');
      expect(server.closes, [
        {'request': request},
      ]);
      pending.complete();
      await t.pumpAndSettle();
      expect(server.closes.last, {'session': 'session1'});
      expect(server.renders.single['session'], 'session2');
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('coalesces queued pages and ignores completions after disposal', (
    t,
  ) async {
    final server = _Server()..rendering = Completer<void>();
    await _show(t, server);
    await _tap(t, '下一页');
    await _tap(t, '下一页');
    expect(server.pages, [0]);
    expect(find.text('3 / 12'), findsOneWidget);
    server.rendering!.complete();
    await t.pumpAndSettle();
    expect(server.pages, [0, 2]);
    server.rendering = Completer<void>();
    await _tap(t, '下一页');
    await t.pumpWidget(const SizedBox.shrink());
    server.rendering!.complete();
    await t.pumpAndSettle();
    expect(server.closes, [
      {'session': 'session1'},
    ]);
    expect(t.takeException(), isNull);
  });

  for (final width in [320.0, 750.0]) {
    testWidgets(
      'vertical page outline follows selection, collapses and expands at width $width',
      (t) async {
        final server = _Server()..count = 300;
        await _show(t, server, width: width);
        await t.pumpAndSettle();
        final list = find.byType(ListView);
        expect(list, findsOneWidget);
        expect(
          t.getRect(list).right,
          lessThanOrEqualTo(t.getRect(find.byType(InteractiveViewer)).left),
        );
        expect(
          t.getTopLeft(find.text('2')).dy,
          greaterThan(t.getTopLeft(find.text('1')).dy),
        );
        expect(server.thumbnails, contains(1));
        expect(server.thumbnails, isNot(contains(0)));
        expect(server.thumbnails.length, lessThan(8));
        expect(
          find.descendant(of: list, matching: find.byType(Image)),
          findsWidgets,
        );
        await _tap(t, '第 2 页');
        await t.pumpAndSettle();
        expect(find.text('2 / 300'), findsOneWidget);
        expect(server.pages, [0, 1]);
        await t.sendKeyEvent(LogicalKeyboardKey.end);
        await t.pumpAndSettle();
        expect(find.text('300').hitTestable(), findsOneWidget);
        expect(find.text('300 / 300'), findsOneWidget);
        expect(server.thumbnails.length, lessThan(16));
        await _tap(t, '收起页面大纲');
        expect(list, findsNothing);
        final last = server.thumbnails.length;
        await t.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await t.pumpAndSettle();
        expect(server.thumbnails.length, last);
        expect(find.text('299 / 300'), findsOneWidget);
        await _tap(t, '展开页面大纲');
        await t.pumpAndSettle();
        expect(find.text('299').hitTestable(), findsOneWidget);
        expect(server.pages, [0, 1, 299, 298]);
        expect(t.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'scrolled outline only fetches settled pages and bounds cache size',
    (t) async {
      final server = _Server()..count = 5000;
      await _show(t, server);
      await t.pumpAndSettle();
      final position = t.widget<ListView>(find.byType(ListView)).controller!;
      final start = server.thumbnails.length;
      position.jumpTo(15000);
      position.jumpTo(30000);
      await t.pump(const Duration(milliseconds: 40));
      expect(server.thumbnails.length, start);
      await t.pump(const Duration(milliseconds: 100));
      await t.pumpAndSettle();
      expect(server.thumbnails.last, greaterThan(200));
      expect(server.pages, [0]);
      for (final offset in [0, 10000, 20000, 30000, 40000, 50000, 60000, 0]) {
        position.jumpTo(offset.toDouble());
        await t.pump(const Duration(milliseconds: 100));
        await t.pumpAndSettle();
        expect(
          position.offset,
          offset,
          reason: 'Rendered ${server.thumbnails}',
        );
        if (offset == 0 && server.thumbnails.length < 20) {
          expect(server.thumbnails.where((page) => page == 1), hasLength(1));
        }
      }
      expect(
        server.thumbnails.where((page) => page == 1),
        hasLength(2),
        reason: 'Rendered ${server.thumbnails}',
      );
      expect(server.pages, [0]);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'one pending thumbnail cannot queue more work before a requested full page',
    (t) async {
      final server = _Server()..thumbnail = Completer<void>();
      await _show(t, server);
      expect(server.thumbnails, hasLength(1));
      await t.sendKeyEvent(LogicalKeyboardKey.end);
      await t.pump();
      expect(server.pages, [0]);
      server.rendering = Completer<void>();
      server.thumbnail!.complete();
      await t.pump();
      expect(server.pages, [0, 11]);
      expect(server.thumbnails, hasLength(1));
      server.rendering!.complete();
      await t.pumpAndSettle();
      expect(find.text('12 / 12'), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );
}
