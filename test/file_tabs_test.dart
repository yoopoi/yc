import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

void main() {
  final local = 'a' * 64, phone = 'b' * 64;
  Finder tab(int n) => find.byKey(ValueKey('file-tab-$n'));
  Finder action(String label) =>
      find.byWidgetPredicate((w) => w is Hit && w.hint == label).first;
  for (final width in [790.0, 1200.0]) {
    testWidgets('keyboard tabs, view, search and history at $width', (t) async {
      t.view.physicalSize = Size(width, 840);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final drops = <J>[];
      bool isOnline = true, canWrite = false;
      (String, String)? last;
      Future<J> call(String op, J a) async {
        if (op == 'state') {
          return {
            'devices': [
              for (final id in [local, phone])
                {
                  'id': id,
                  'platform': id == local ? 'Windows' : 'Android',
                  'self': id == local,
                  'online': id == local || isOnline,
                  'name': id == local ? 'Windows' : 'Android',
                  'paired': true,
                  'stats': {'writable': canWrite},
                },
            ],
          };
        }
        if (op == 'list') {
          last = (a['device'], a['path']);
          final root = a['path'] == '';
          final path = root ? 'Docs' : 'Docs/Data';
          return {
            'entries': [
              {
                'name': root ? 'Docs' : 'Data',
                'path': path,
                'dir': true,
                'size': 0,
                'time': 51,
              },
              {
                'name': 'index.md',
                'path': root ? 'index.md' : 'Docs/index.md',
                'dir': false,
                'size': 205,
                'time': 52,
              },
            ],
          };
        }
        if (op == 'dropTransfer') {
          drops.add(a);
          return {'count': 1};
        }
        return {};
      }

      Future<void> tap(Finder f) async {
        await t.tap(f);
        await t.pumpAndSettle();
      }

      Future<void> key(
        LogicalKeyboardKey k, {
        bool alt = false,
        bool shift = false,
      }) async {
        final mod = alt
            ? LogicalKeyboardKey.altLeft
            : LogicalKeyboardKey.controlLeft;
        await t.sendKeyDownEvent(mod);
        if (shift) await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await t.sendKeyEvent(k);
        if (shift) await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await t.sendKeyUpEvent(mod);
        await t.pumpAndSettle();
      }

      Future<void> dragTo(int id, {bool cancel = false}) async {
        final mouse = await t.startGesture(
          t.getCenter(find.text('index.md')),
          kind: PointerDeviceKind.mouse,
        );
        await mouse.moveBy(const Offset(24, 0));
        await t.pump();
        await mouse.moveTo(t.getCenter(tab(id)));
        await t.pump(const Duration(milliseconds: 100));
        if (cancel) await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await mouse.up();
        await mouse.removePointer();
        await t.pumpAndSettle();
      }

      await t.pumpWidget(SyncDesk(call: call, home: Workspace(call: call)));
      await t.pumpAndSettle();
      await tap(find.text('文件管理').first);
      await tap(find.text('Docs').last);
      await tap(action('切换视图'));
      await t.enterText(find.byType(CupertinoTextField).first, 'index');
      await t.pumpAndSettle();
      await key(LogicalKeyboardKey.keyT);
      expect(last, (local, ''));
      expect(find.byType(GridView), findsNothing);
      expect(tab(2), findsOneWidget);
      await tap(find.text('Android').first);
      expect(last, (phone, ''));
      await tap(find.text('Docs').last);
      await key(LogicalKeyboardKey.tab);
      expect(last, (local, 'Docs'));
      expect(find.byType(GridView), findsOneWidget);
      expect(
        t
            .widget<CupertinoTextField>(find.byType(CupertinoTextField).first)
            .controller!
            .text,
        'index',
      );
      expect(find.text('Data'), findsNothing);
      await key(LogicalKeyboardKey.arrowLeft, alt: true);
      expect(last, (local, ''));
      await key(LogicalKeyboardKey.tab, shift: true);
      expect(last, (phone, 'Docs'));
      await key(LogicalKeyboardKey.arrowLeft, alt: true);
      expect(last, (phone, ''));
      await tap(tab(1));
      await key(LogicalKeyboardKey.arrowRight, alt: true);
      expect(last, (local, 'Docs'));
      await tap(find.text('我的设备').first);
      await tap(find.text('文件管理').first);
      expect(last, (local, 'Docs'));
      await dragTo(3);
      expect(find.textContaining('目标只读'), findsOneWidget);
      expect(drops, isEmpty);
      isOnline = false;
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      await dragTo(3);
      expect(find.textContaining('目标设备离线'), findsOneWidget);
      expect(drops, isEmpty);
      isOnline = canWrite = true;
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      await dragTo(3, cancel: true);
      expect(drops, isEmpty);
      await dragTo(3);
      expect(drops.single['to'], phone);
      await key(LogicalKeyboardKey.keyW);
      expect(tab(1), findsNothing);
      expect(last, (local, ''));
      await key(LogicalKeyboardKey.keyW);
      expect(last, (phone, ''));
      await key(LogicalKeyboardKey.keyW);
      expect(tab(3), findsNothing);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }
}
