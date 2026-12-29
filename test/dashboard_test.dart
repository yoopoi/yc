import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';

void main() {
  for (final width in [320.0, 820.0, 1240.0]) {
    testWidgets(
      'device shortcuts, connection status and navigation at $width',
      (t) async {
        t.view.physicalSize = Size(width, 760);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        final local = 'a' * 64, pc = 'b' * 64;
        String? listed;
        Future<J> call(String op, J args) async {
          if (op == 'state') {
            return {
              'devices': [
                for (final id in width == 820 ? [pc, local] : [local, pc])
                  <String, dynamic>{
                    'id': id,
                    'self': id == local,
                    'platform': id == local ? 'Android' : 'Windows',
                    'name': id == local ? 'Pocket' : 'Desktop',
                    'online': true,
                    'paired': true,
                    'stats': {'free': 1230000000, 'total': 3450000000},
                  },
              ],
              'tasks': [
                <String, dynamic>{
                  'state': 'reconnecting',
                  'total': 200,
                  'done': 42,
                  'to': pc,
                },
              ],
            };
          }
          if (op == 'list') {
            listed = args['device'];
            return {'entries': <J>[]};
          }
          return {};
        }

        await t.pumpWidget(SyncDesk(call: call, home: Workspace(call: call)));
        await t.pumpAndSettle();
        // Local information is a separate card, never a peer or sidebar row.
        expect(find.text('Pocket'), findsOneWidget);
        expect(find.text('Desktop'), findsNWidgets(width >= 760 ? 2 : 1));
        expect(find.text('1 台已连接'), findsOneWidget);
        expect(find.text('1 项等待重连'), findsOneWidget);
        final files = find.text('浏览文件');
        await t.ensureVisible(files);
        await t.tap(files);
        await t.pumpAndSettle();
        expect(listed, pc);
        if (width >= 760) {
          await t.tap(find.byIcon(I.panelLeft));
          await t.pumpAndSettle();
          expect(find.text('我的设备'), findsNothing);
          await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await t.sendKeyEvent(LogicalKeyboardKey.keyF);
          await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await t.pumpAndSettle();
          expect(
            t
                .widget<CupertinoTextField>(
                  find.byType(CupertinoTextField).first,
                )
                .focusNode
                ?.hasFocus,
            true,
          );
          await t.sendKeyEvent(LogicalKeyboardKey.escape);
          await t.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
          await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
          await t.pumpAndSettle();
          expect(find.text('Pocket'), findsOneWidget);
          await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
          await t.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
          await t.pumpAndSettle();
          expect(find.text('Pocket'), findsNothing);
          await t.tap(find.byIcon(I.panelLeft));
          await t.pumpAndSettle();
          expect(find.text('我的设备'), findsOneWidget);
        }
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox());
        await t.pumpAndSettle();
      },
    );
  }
}
