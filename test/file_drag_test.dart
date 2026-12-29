import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

final _pc = 'a' * 64;
final _phone = 'b' * 64;

J _item(String path, {bool dir = false}) => {
  'name': path.split('/').last,
  'path': path,
  'size': dir ? 0 : 128,
  'time': 42,
  'dir': dir,
};

class _Api {
  final drops = <J>[];
  final jobs = <J>[];
  int extraFiles = 0;
  (String, String)? lastList;

  Future<J> call(String op, J args) async {
    switch (op) {
      case 'state':
        return {
          'devices': [
            for (final id in [_pc, _phone])
              <String, dynamic>{
                'id': id,
                'name': id == _pc ? 'Desktop' : 'Phone',
                'platform': id == _pc ? 'Windows' : 'Android',
                'self': id == _pc,
                'online': true,
                'paired': true,
                'stats': {'writable': true},
              },
          ],
          'tasks': jobs,
        };
      case 'list':
        lastList = (args['device'], args['path']);
        return {
          'entries': [
            if (args['path'] == '') ...[
              _item('Inbox', dir: true),
              _item('Work', dir: true),
              _item('Notes.txt'),
              for (int i = 0; i < extraFiles; i++)
                _item('Record-${i.toString().padLeft(2, '0')}.md'),
            ],
            if (args['path'] == 'Work') _item('Work/Project.py'),
          ],
        };
      case 'dropTransfer':
        drops.add(args);
        return {'batch': 'test', 'count': (args['items'] as List).length};
    }
    return {};
  }
}

Finder _tab(int id) => find.byKey(ValueKey('file-tab-$id'));
Finder _action(String hint) =>
    find.byWidgetPredicate((w) => w is Hit && w.hint == hint).first;

Future<void> _tap(WidgetTester t, Finder target) async {
  await t.tap(target);
  await t.pumpAndSettle();
}

Future<void> _mouse(
  WidgetTester t,
  Finder from, {
  int buttons = kPrimaryButton,
  Finder? dropOn,
}) async {
  final destination = dropOn == null ? null : t.getCenter(dropOn);
  final mouse = await t.startGesture(
    t.getCenter(from),
    buttons: buttons,
    kind: PointerDeviceKind.mouse,
  );
  if (destination != null) {
    await mouse.moveBy(const Offset(25, 0));
    await t.pump();
    await mouse.moveTo(destination);
    await t.pump(const Duration(milliseconds: 80));
  }
  await mouse.up();
  await mouse.removePointer();
  await t.pumpAndSettle();
}

Future<_Api> _open(WidgetTester t, {int extraFiles = 0}) async {
  t.view.physicalSize = const Size(1200, 800);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final api = _Api()..extraFiles = extraFiles;
  await t.pumpWidget(SyncDesk(call: api.call, home: Workspace(call: api.call)));
  await t.pumpAndSettle();
  await _tap(t, find.text('文件管理').first);
  expect(api.lastList, (_pc, ''));
  return api;
}

void main() {
  testWidgets('local folder stays accessible outside the peer list', (t) async {
    final api = await _open(t);
    final local = find.text('本机共享目录').first;
    expect(t.getCenter(local).dy, lessThan(t.getCenter(find.text('设备列表')).dy));
    await _tap(t, find.text('Phone'));
    expect(api.lastList, (_phone, ''));
    await _mouse(t, find.text('Notes.txt'), dropOn: local);
    expect(api.drops.single['to'], _pc);
    expect(api.drops.single['items'].single['device'], _phone);
    await _tap(t, local);
    expect(find.text('Notes.txt'), findsOneWidget);
    expect(_tab(1), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('middle-click and context menu open independent folder tabs', (
    t,
  ) async {
    final api = await _open(t);
    await _mouse(t, find.text('Work'), buttons: kMiddleMouseButton);
    expect(api.lastList, (_pc, 'Work'));
    expect(find.text('Project.py'), findsOneWidget);
    expect(_tab(2), findsOneWidget);
    await _tap(t, _tab(1));
    expect(find.text('Notes.txt'), findsOneWidget);
    await _mouse(t, find.text('Inbox'), buttons: kSecondaryButton);
    await _tap(t, find.text('在新标签页打开'));
    expect(api.lastList, (_pc, 'Inbox'));
    expect(_tab(3), findsOneWidget);
    expect(find.textContaining('资源管理器拖入'), findsOneWidget);
    expect(api.drops, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
  });

  for (final grid in [false, true]) {
    testWidgets(
      'drag a file or directory onto a folder and ancestor, grid=$grid',
      (t) async {
        final api = await _open(t);
        if (grid) await _tap(t, _action('切换视图'));
        await _mouse(t, find.text('Notes.txt'), dropOn: find.text('Inbox'));
        expect(api.drops.single['folder'], 'Inbox');
        expect(api.drops.single['to'], _pc);
        expect(api.drops.single['items'].single['path'], 'Notes.txt');
        await _mouse(t, find.text('Work'), dropOn: find.text('Inbox'));
        expect(api.drops, hasLength(2));
        expect(api.drops.last['items'].single['dir'], isTrue);
        expect(api.drops.last['folder'], 'Inbox');
        await _tap(t, find.text('Work'));
        await _mouse(t, find.text('Project.py'), dropOn: _action('转到 Desktop'));
        expect(api.drops, hasLength(3));
        expect(api.drops.last['folder'], '');
        expect(api.drops.last['items'].single['path'], 'Work/Project.py');
        await t.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('drag a checked file and folder onto a different device tab', (
    t,
  ) async {
    final api = await _open(t);
    await _tap(t, _action('新建标签页'));
    await _tap(t, find.text('Phone').last);
    await _tap(t, find.text('Inbox'));
    expect(api.lastList, (_phone, 'Inbox'));
    await _tap(t, _tab(1));
    await _tap(t, _action('选择 Work'));
    await _tap(t, _action('选择 Notes.txt'));
    await _mouse(t, find.text('Notes.txt'), dropOn: _tab(2));
    final transfer = api.drops.single;
    expect(transfer['to'], _phone);
    expect(transfer['folder'], 'Inbox');
    final files = List<J>.from(transfer['items']);
    expect(files.map((e) => e['path']), unorderedEquals(['Notes.txt', 'Work']));
    expect(files.map((e) => e['device']), everyElement(_pc));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('hovering a tab keeps the drag alive through directory reload', (
    t,
  ) async {
    final api = await _open(t);
    await _tap(t, _action('新建标签页'));
    await _tap(t, find.text('Phone').last);
    await _tap(t, find.text('Inbox'));
    await _tap(t, _tab(1));
    await _tap(t, _action('选择 Notes.txt'));
    await _tap(t, _action('选择 Work'));
    final mouse = await t.startGesture(
      t.getCenter(find.text('Notes.txt')),
      kind: PointerDeviceKind.mouse,
    );
    await mouse.moveBy(const Offset(20, 0));
    await t.pump();
    await mouse.moveTo(t.getCenter(_tab(2)));
    await t.pump(const Duration(milliseconds: 900));
    await t.pumpAndSettle();
    expect(api.lastList, (_phone, 'Inbox'));
    expect(api.drops, isEmpty);
    await mouse.moveTo(t.getCenter(find.text('文件夹为空')));
    await t.pump();
    await mouse.up();
    await mouse.removePointer();
    await t.pumpAndSettle();
    final drop = api.drops.single;
    expect(drop['folder'], 'Inbox');
    expect(drop['to'], _phone);
    final entries = List<J>.from(drop['items']);
    expect(entries, hasLength(2));
    expect(entries.map((e) => e['device']), everyElement(_pc));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('duplicate directories keep independent scroll positions', (
    t,
  ) async {
    await _open(t, extraFiles: 65);
    Scrollable.of(t.element(find.text('Notes.txt'))).position.jumpTo(590);
    await t.pumpAndSettle();
    expect(find.text('Notes.txt').hitTestable(), findsNothing);
    final y = t.getTopLeft(find.text('Record-11.md')).dy;
    await _tap(t, _action('新建标签页'));
    await _tap(t, find.text('本机共享目录').last);
    expect(find.text('Notes.txt').hitTestable(), findsOneWidget);
    await _tap(t, _tab(1));
    expect(t.getTopLeft(find.text('Record-11.md')).dy, closeTo(y, .01));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('drop history shows the actual destination and opens it', (
    t,
  ) async {
    final api = await _open(t);
    api.jobs.addAll([
      for (final name in ['a.txt', 'b.txt'])
        {
          ..._item(name),
          'batch': 'files',
          'drop': true,
          'external': true,
          'key': name,
          'from': _pc,
          'to': _phone,
          'folder': 'Work',
          'at': 42,
          'done': 128,
          'total': 128,
          'state': 'complete',
        },
    ]);
    await t.pump(const Duration(seconds: 2));
    await _tap(t, find.text('传输记录').first);
    expect(find.textContaining('从资源管理器复制 2 项'), findsOneWidget);
    await _tap(t, find.text('Phone / Work'));
    expect(find.text('b.txt'), findsOneWidget);
    await _tap(t, _action('打开目标目录'));
    expect(api.lastList, (_phone, 'Work'));
    await t.pumpWidget(const SizedBox.shrink());
  });
}
