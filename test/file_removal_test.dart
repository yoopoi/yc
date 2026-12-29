import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

final _pc = 'a' * 64, _phone = 'b' * 64;

class _TrashDesk {
  final contents = {
    for (final id in [_pc, _phone]) id: ['a.txt', 'b.txt', 'c.txt'],
  };
  final changes = <J>[], lists = <String>[];
  int polls = 0;
  bool online = true, rejectSecond = false;
  String share = 'original';
  Completer<void>? second;

  Future<J> call(String op, J args) async {
    switch (op) {
      case 'state':
        polls++;
        return {
          'root': 'Shared',
          'shareId': share,
          'shareRevision': 3 - contents[_pc]!.length,
          'devices': [
            for (final id in [_pc, _phone])
              {
                'id': id,
                'self': id == _pc,
                'platform': id == _pc ? 'Windows' : 'Android',
                'name': id == _pc ? 'PC' : 'Phone',
                'online': id == _pc || online,
                'paired': true,
                'stats': {'writable': true, 'shareId': 'remote'},
              },
          ],
        };
      case 'list':
        lists.add(args['device']);
        return {
          'entries': [
            for (final name in contents[args['device']]!)
              {'name': name, 'path': name, 'dir': false, 'size': 1, 'time': 1},
          ],
        };
      case 'change':
        changes.add(args);
        if (changes.length == 2) {
          await second?.future;
          if (rejectSecond) throw const FormatException('文件被占用');
        }
        contents[args['device']]!.remove(args['path']);
    }
    return {};
  }
}

Finder _action(String hint) =>
    find.byWidgetPredicate((w) => w is Hit && w.hint == hint);

Future<void> _tap(WidgetTester t, Finder target) async {
  await t.tap(target.first);
  await t.pumpAndSettle();
}

Future<void> _show(WidgetTester t, _TrashDesk desk) async {
  t.view.physicalSize = const Size(1200, 840);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(SyncDesk(call: desk.call, home: Workspace(call: desk.call)));
  await t.pumpAndSettle();
  await _tap(t, find.text('文件管理'));
}

Future<void> _remove(WidgetTester t) async {
  await _tap(t, _action('移入回收站'));
  await _tap(t, find.text('确认'));
}

void main() {
  testWidgets('a slow batch suppresses intermediate directory refreshes', (
    t,
  ) async {
    final desk = _TrashDesk()..second = Completer<void>();
    await _show(t, desk);
    await _tap(t, _action('全选'));
    await _remove(t);
    expect(desk.changes, hasLength(2));
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(desk.lists, [_pc]);
    final before = desk.polls;
    desk.second!.complete();
    await t.pump();
    await t.pump();
    expect(desk.polls, before + 1);
    expect(desk.lists, [_pc, _pc]);
    expect(desk.changes.map((e) => e['path']), ['a.txt', 'b.txt', 'c.txt']);
    expect(desk.changes.every((e) => e['shareId'] == 'original'), isTrue);
    expect(find.text('文件夹为空'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('deleting on PC preserves the same selection on another tab', (
    t,
  ) async {
    final desk = _TrashDesk()..second = Completer<void>();
    await _show(t, desk);
    await _tap(t, _action('全选'));
    await _remove(t);
    await _tap(t, find.text('Phone'));
    await _tap(t, _action('选择 a.txt'));
    desk.second!.complete();
    await t.pumpAndSettle();
    expect(desk.lists, [_pc, _phone]);
    expect(desk.changes.map((e) => e['device']), [_pc, _pc, _pc]);
    expect(find.text('已选 1 项'), findsOneWidget);
    await _tap(t, find.byKey(const ValueKey('file-tab-1')));
    expect(find.text('文件夹为空'), findsOneWidget);
    expect(find.text('已选 0 项'), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('failed and unattempted items remain selected for retry', (
    t,
  ) async {
    final desk = _TrashDesk()..rejectSecond = true;
    await _show(t, desk);
    await _tap(t, _action('全选'));
    await _remove(t);
    expect(find.textContaining('文件被占用'), findsOneWidget);
    expect(find.text('已选 2 项'), findsOneWidget);
    expect(desk.lists, [_pc, _pc]);
    await _remove(t);
    expect(desk.contents[_pc], isEmpty);
    expect(desk.lists, [_pc, _pc, _pc]);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a changed share stops the batch before the next item', (
    t,
  ) async {
    final desk = _TrashDesk()..second = Completer<void>();
    await _show(t, desk);
    await _tap(t, _action('全选'));
    await _remove(t);
    desk.share = 'replacement';
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    desk.second!.complete();
    await t.pumpAndSettle();
    expect(desk.changes, hasLength(2));
    expect(find.textContaining('操作已停止'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an offline peer loses write actions even with cached grants', (
    t,
  ) async {
    final desk = _TrashDesk();
    await _show(t, desk);
    await _tap(t, find.text('Phone'));
    await _tap(t, _action('选择 a.txt'));
    expect(_action('移入回收站'), findsOneWidget);
    desk.online = false;
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(_action('移入回收站'), findsNothing);
    expect(find.text('只读'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });
}
