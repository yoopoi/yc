import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

final _pc = 'a' * 64, _phone = 'b' * 64;

class _Browser {
  final drops = <J>[], lists = <J>[];
  int polls = 0;
  bool paired = true;
  int phoneRevision = 0;
  Future<J> call(String op, J a) async {
    switch (op) {
      case 'state':
        polls++;
        return {
          'devices': [
            for (final id in [_pc, if (paired) _phone])
              {
                'id': id,
                'self': id == _pc,
                'name': id == _pc ? 'Computer' : 'Android',
                'platform': id == _pc ? 'Windows' : 'Android',
                'paired': true,
                'online': true,
                'stats': {'writable': true, 'shareRevision': phoneRevision},
              },
          ],
        };
      case 'list':
        lists.add(a);
        final remote = a['device'] == _phone;
        final folder = remote ? 'Camera' : 'Projects';
        final prefix = a['path'] == '' ? '' : '${a['path']}/';
        final name = remote ? 'photo.png' : 'main.dart';
        return {
          'entries': [
            if (prefix.isEmpty)
              {
                'name': folder,
                'path': folder,
                'dir': true,
                'size': 0,
                'time': 1,
              },
            {
              'name': name,
              'path': '$prefix$name',
              'dir': false,
              'size': 34,
              'time': 1,
            },
          ],
        };
      case 'dropTransfer':
        drops.add(a);
        return {'count': 1};
    }
    return {};
  }
}

Finder _pane(bool right) =>
    find.byKey(ValueKey(right ? 'file-pane-right' : 'file-pane-left'));
Finder _in(bool right, Finder f) =>
    find.descendant(of: _pane(right), matching: f);
Finder _tab(int id) => find.byKey(ValueKey('file-tab-$id'));
Finder _action(String label) => find.byWidgetPredicate(
  (w) => w is Hit && (w.hint?.startsWith(label) ?? false),
);
Future<void> _tap(WidgetTester t, Finder f) async {
  await t.tap(f.first);
  await t.pumpAndSettle();
}

Future<void> _key(
  WidgetTester t,
  LogicalKeyboardKey key, {
  bool ctrl = false,
  bool shift = false,
}) async {
  if (ctrl) await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  if (shift) await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await t.sendKeyEvent(key);
  if (shift) await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  if (ctrl) await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await t.pumpAndSettle();
}

Future<_Browser> _launch(
  WidgetTester t,
  double width, {
  bool split = true,
}) async {
  t.view.physicalSize = Size(width, 780);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final app = _Browser();
  await t.pumpWidget(SyncDesk(call: app.call, home: Workspace(call: app.call)));
  await t.pumpAndSettle();
  await _tap(t, find.text('文件管理'));
  if (split) await _tap(t, _action('双窗格'));
  return app;
}

Future<void> _drag(WidgetTester t, Finder from, Finder to) async {
  final pointer = await t.startGesture(
    t.getCenter(from.first),
    kind: PointerDeviceKind.mouse,
  );
  await pointer.moveBy(const Offset(24, 0));
  await t.pump();
  await pointer.moveTo(t.getCenter(to.first));
  await t.pump(const Duration(milliseconds: 120));
  await pointer.up();
  await pointer.removePointer();
  await t.pumpAndSettle();
}

void main() {
  for (final width in [760.0, 1190.0, 1560.0]) {
    testWidgets(
      'both panes own tabs, history, search, views and selection at $width',
      (t) async {
        final app = await _launch(t, width);
        expect(_in(false, _tab(1)), findsOneWidget);
        expect(_in(true, _tab(2)), findsOneWidget);
        expect(app.lists.map((e) => e['device']), [_pc, _phone]);
        await _tap(t, _in(true, find.text('Camera')));
        expect(app.lists.last['path'], 'Camera');
        await _key(t, LogicalKeyboardKey.keyT, ctrl: true);
        expect(_in(true, _tab(3)), findsOneWidget);
        await _key(t, LogicalKeyboardKey.tab, ctrl: true);
        expect(app.lists.last['path'], 'Camera');
        await _key(t, LogicalKeyboardKey.f6);
        await _key(t, LogicalKeyboardKey.keyT, ctrl: true);
        expect(_in(false, _tab(4)), findsOneWidget);
        await _tap(t, _in(false, find.text('Projects')));
        await _tap(t, _in(false, _action('切换视图')));
        expect(_in(false, find.byType(GridView)), findsOneWidget);
        expect(_in(true, find.byType(GridView)), findsNothing);
        await _key(t, LogicalKeyboardKey.keyF, ctrl: true);
        final leftField = _in(false, find.byType(CupertinoTextField));
        await t.enterText(leftField, 'main');
        await t.pumpAndSettle();
        await _tap(t, _in(true, _action('选择 photo.png')));
        expect(_in(true, find.text('已选 1 项')), findsOneWidget);
        await _key(t, LogicalKeyboardKey.keyE, ctrl: true, shift: true);
        expect(_pane(true), findsNothing);
        await _tap(t, _action('双窗格'));
        expect(_in(true, find.text('已选 1 项')), findsOneWidget);
        expect(
          t.widget<CupertinoTextField>(leftField).controller!.text,
          'main',
        );
        await _tap(t, width < 920 ? _action('我的设备') : find.text('我的设备'));
        await _tap(t, find.text('文件管理'));
        expect(_in(true, _tab(2)), findsOneWidget);
        expect(_in(false, _tab(4)), findsOneWidget);
        expect(_in(true, find.text('已选 1 项')), findsOneWidget);
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'a folder or tab context menu opens a new tab on the opposite side',
    (t) async {
      final app = await _launch(t, 1290, split: false);
      await t.tap(find.text('Projects'), buttons: kSecondaryMouseButton);
      await t.pumpAndSettle();
      await _tap(t, find.text('在另一窗格中打开'));
      expect(_in(true, _tab(2)), findsOneWidget);
      expect(app.lists.last['path'], 'Projects');
      await t.tap(_tab(2), buttons: kSecondaryMouseButton);
      await t.pumpAndSettle();
      await _tap(t, find.text('在另一窗格中打开'));
      expect(_in(false, _tab(3)), findsOneWidget);
      expect(_in(true, _tab(2)), findsOneWidget);
      expect(app.lists.last['path'], 'Projects');
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'one poll refreshes the right pane while the left keeps its selection',
    (t) async {
      final app = await _launch(t, 1300);
      await _tap(t, _in(false, _action('选择 main.dart')));
      final polls = app.polls;
      app.phoneRevision++;
      await t.pump(const Duration(milliseconds: 1100));
      await t.pumpAndSettle();
      expect(app.polls, polls + 1);
      expect(app.lists.map((l) => l['device']), [_pc, _phone, _phone]);
      app.paired = false;
      await t.pump(const Duration(milliseconds: 1100));
      await t.pumpAndSettle();
      expect(_in(false, find.text('已选 1 项')), findsOneWidget);
      expect(_in(true, find.text('photo.png')), findsNothing);
      expect(_in(true, find.text('main.dart')), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('cross-pane drags, focus routing and clipboard sharing', (
    t,
  ) async {
    final app = await _launch(t, 1280);
    await _drag(
      t,
      _in(false, find.text('main.dart')),
      _in(true, find.text('Camera')),
    );
    expect(app.drops.single['to'], _phone);
    expect(app.drops.single['folder'], 'Camera');
    expect(app.drops.single['items'].first['device'], _pc);
    await _drag(t, _in(true, find.text('Camera')), _in(false, _tab(1)));
    expect(app.drops.last['to'], _pc);
    expect(app.drops.last['items'].first['dir'], true);
    await _tap(t, _in(false, _action('选择 main.dart')));
    await _key(t, LogicalKeyboardKey.keyC, ctrl: true);
    await _key(t, LogicalKeyboardKey.f6);
    await _key(t, LogicalKeyboardKey.keyV, ctrl: true);
    expect(find.text('来自 Computer'), findsOneWidget);
    await t.tapAt(const Offset(6, 6));
    await t.pumpAndSettle();
    // The local device name is now a breadcrumb in the left pane. Use the
    // dedicated sidebar folder shortcut without changing the focused pane.
    final sidebar = find.ancestor(
      of: find.text('设备列表'),
      matching: find.byType(ListView),
    );
    expect(
      find.descendant(of: sidebar, matching: find.text('Computer')),
      findsNothing,
    );
    final localFolder = find.descendant(
      of: sidebar,
      matching: find.text('本机共享目录'),
    );
    expect(localFolder, findsOneWidget);
    await _tap(t, localFolder);
    expect(_in(true, find.text('main.dart')), findsOneWidget);
    expect(_in(false, find.text('已选 1 项')), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'resizing, closing the last left tab and switching back preserve right tabs',
    (t) async {
      await _launch(t, 1340);
      final left = t.getSize(_pane(false)).width;
      await t.drag(
        find.byKey(const ValueKey('pane-divider')),
        const Offset(165, 0),
      );
      await t.pumpAndSettle();
      expect(t.getSize(_pane(false)).width, greaterThan(left));
      await _tap(t, _in(true, find.text('Camera')));
      await _key(t, LogicalKeyboardKey.keyT, ctrl: true);
      await _key(t, LogicalKeyboardKey.tab, ctrl: true);
      await _key(t, LogicalKeyboardKey.f6);
      await _key(t, LogicalKeyboardKey.keyW, ctrl: true);
      expect(_pane(true), findsNothing);
      expect(_tab(1), findsNothing);
      expect(_tab(2), findsOneWidget);
      expect(_tab(3), findsOneWidget);
      expect(find.text('photo.png'), findsOneWidget);
      await _tap(t, _action('双窗格'));
      expect(_in(true, _tab(4)), findsOneWidget);
      expect(_in(false, _tab(2)), findsOneWidget);
      await _key(t, LogicalKeyboardKey.f6);
      await _key(t, LogicalKeyboardKey.keyW, ctrl: true);
      expect(_pane(true), findsNothing);
      expect(_tab(2), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
