import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

final _pc = 'a' * 64, _phone = 'b' * 64;

class _Desk {
  String local = 'one', remote = 'old';
  bool online = true;
  int version = 0;
  Completer<void>? pending;
  final lists = <J>[], copies = <J>[];
  Future<J> call(String op, J args) async {
    switch (op) {
      case 'state':
        return {
          'root': local,
          'shareId': local,
          'shareRevision': 0,
          'devices': [
            for (final id in [_pc, _phone])
              {
                'id': id,
                'self': id == _pc,
                'name': id == _pc ? 'PC' : 'Phone',
                'platform': id == _pc ? 'Windows' : 'Android',
                'paired': true,
                'online': id == _pc || online,
                if (id == _phone && online)
                  'stats': {
                    'shareRevision': version,
                    'shareId': remote,
                    'writable': true,
                  },
              },
          ],
        };
      case 'list':
        lists.add(args);
        final phone = args['device'] == _phone;
        final name = phone ? 'doc-$version.md' : 'local.txt';
        if (phone) {
          if (!online) throw const FormatException('离线');
          await pending?.future;
        }
        return {
          'entries': [
            {'name': name, 'path': name, 'dir': false, 'size': 42, 'time': 8},
          ],
        };
      case 'dropTransfer':
        copies.add(args);
    }
    return {};
  }
}

Finder _tab(int id) => find.byKey(ValueKey('file-tab-$id'));

class _LiveDesk extends _Desk {
  final deltas = <J>[], covers = <J>[];
  Map<String, J> updates = {};
  Completer<J>? delayed;
  J entry(String name, [int time = 1]) => {
    'name': name,
    'path': name,
    'time': time,
    'size': 25,
    'dir': false,
  };
  @override
  Future<J> call(String op, J args) async {
    final owner = args['device'];
    switch (op) {
      case 'state':
        final state = await super.call(op, args);
        ((state['devices'] as List).last['stats'] as J?)?['thumbnails'] = true;
        return {...state, 'thumbnails': true};
      case 'list':
        lists.add(args);
        return {
          'cursor': 'v1',
          'entries': owner == _phone
              ? [entry('plan.docx'), entry('notes.txt')]
              : [entry('costs.xlsx'), entry('local.txt')],
        };
      case 'delta':
        deltas.add(args);
        if (delayed != null && owner == _phone) return delayed!.future;
        return updates.remove(owner) ??
            {'cursor': args['cursor'], 'removed': [], 'upserts': []};
      case 'thumbnail':
        covers.add(args);
        return {
          'lines': [owner == _pc ? 'time\titems' : 'Page ${args['time']}'],
        };
    }
    return super.call(op, args);
  }
}

Finder _action(String hint) =>
    find.byWidgetPredicate((w) => w is Hit && w.hint == hint);
Future<void> _tap(WidgetTester t, Finder f) async {
  await t.tap(f.first);
  await t.pumpAndSettle();
}

Future<void> _start(WidgetTester t, _Desk desk) async {
  t.view.physicalSize = const Size(1200, 840);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(SyncDesk(call: desk.call, home: Workspace(call: desk.call)));
  await t.pumpAndSettle();
  await _tap(t, find.text('文件管理'));
}

Future<void> _tick(WidgetTester t) async {
  await t.pump(const Duration(milliseconds: 1250));
  await t.pump();
}

Future<void> _ctrl(WidgetTester t, LogicalKeyboardKey key) async {
  await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await t.sendKeyEvent(key);
  await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await t.pumpAndSettle();
}

void main() {
  testWidgets(
    'active panes merge only deltas, retain selection and reuse unchanged covers',
    (t) async {
      final desk = _LiveDesk();
      await _start(t, desk);
      await _tap(t, _action('双窗格  Ctrl + Shift + E'));
      await t.pump(const Duration(milliseconds: 120));
      await t.pump();
      expect(desk.lists.every((a) => a['watch'] == true), isTrue);
      expect(desk.covers, hasLength(2));
      expect(find.text('Page 1'), findsOneWidget);
      await _tap(t, _action('选择 notes.txt'));
      desk.updates = {
        _pc: {
          'cursor': 'v2',
          'removed': ['local.txt'],
          'upserts': [desk.entry('added.txt')],
        },
        _phone: {
          'cursor': 'r2',
          'removed': [],
          'upserts': [desk.entry('plan.docx', 2)],
        },
      };
      await _tick(t);
      await t.pump(const Duration(milliseconds: 120));
      await t.pump();
      expect(find.text('added.txt'), findsOneWidget);
      expect(find.text('local.txt'), findsNothing);
      expect(find.text('已选 1 项'), findsOneWidget);
      expect(find.text('Page 2'), findsOneWidget);
      expect(desk.covers, hasLength(3));
      desk.updates[_phone] = {
        'cursor': 'r3',
        'removed': ['notes.txt'],
        'upserts': [],
      };
      await _tick(t);
      expect(find.text('已选 1 项'), findsNothing);
      expect(
        desk.deltas.lastWhere((d) => d['device'] == _phone)['cursor'],
        'r2',
      );
      expect(desk.lists, hasLength(2));
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'late deltas do not cross tabs, F5 explicitly reconciles the open directory',
    (t) async {
      final desk = _LiveDesk();
      await _start(t, desk);
      await _tap(t, find.text('Phone'));
      desk.delayed = Completer<J>();
      await _tick(t);
      await _tap(t, _tab(1));
      desk.delayed!.complete({
        'cursor': 'other',
        'entries': [desk.entry('stale.txt')],
      });
      await t.pumpAndSettle();
      expect(find.text('stale.txt'), findsNothing);
      expect(find.text('costs.xlsx'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.f5);
      await t.pumpAndSettle();
      expect(desk.lists.last['force'], isTrue);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'coalesces peer changes while reading and reloads once on reconnect',
    (t) async {
      final desk = _Desk();
      await _start(t, desk);
      await _tap(t, find.text('Phone'));
      expect(find.text('doc-0.md'), findsOneWidget);
      desk.pending = Completer<void>();
      for (var i = 1; i <= 4; i++) {
        desk.version = i;
        await _tick(t);
      }
      expect(desk.lists, hasLength(3));
      desk.pending!.complete();
      await t.pumpAndSettle();
      expect(find.text('doc-4.md'), findsOneWidget);
      expect(desk.lists, hasLength(4));
      desk.online = false;
      await _tick(t);
      await t.sendKeyEvent(LogicalKeyboardKey.f5);
      await t.pumpAndSettle();
      expect(find.textContaining('离线'), findsWidgets);
      expect(find.text('doc-4.md'), findsOneWidget);
      expect(find.textContaining('对方可在设备详情中开启写入'), findsNothing);
      expect(desk.lists, hasLength(4));
      await _tap(t, _tab(1));
      await _tap(t, _tab(2));
      expect(find.text('重新连接'), findsOneWidget);
      expect(desk.lists, hasLength(5));
      desk.online = true;
      await _tick(t);
      await _tick(t);
      await t.pumpAndSettle();
      expect(find.text('doc-4.md'), findsOneWidget);
      expect(desk.lists, hasLength(6));
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'root change invalidates only affected tabs and the old cut source',
    (t) async {
      final desk = _Desk();
      await _start(t, desk);
      await _tap(t, _action('选择 local.txt'));
      await _ctrl(t, LogicalKeyboardKey.keyX);
      await _tap(t, find.text('Phone'));
      await _tap(t, _action('选择 doc-0.md'));
      desk.local = 'two';
      await _tick(t);
      expect(_tab(1), findsNothing);
      expect(_tab(2), findsOneWidget);
      expect(find.text('已选 1 项'), findsOneWidget);
      await _ctrl(t, LogicalKeyboardKey.keyV);
      expect(find.text('没有共享的剪贴板文件'), findsOneWidget);
      await t.tapAt(const Offset(4, 4));
      await t.pumpAndSettle();
      desk.online = false;
      await _tick(t);
      desk.remote = 'replacement';
      desk.online = true;
      await _tick(t);
      await t.pumpAndSettle();
      expect(_tab(2), findsNothing);
      expect(_tab(3), findsOneWidget);
      expect(find.text('已选 1 项'), findsNothing);
      expect(desk.lists.last['shareId'], 'replacement');
      expect(desk.lists.last['path'], '');
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'hover switch accepts a tab drop before the remote list completes',
    (t) async {
      final desk = _Desk();
      await _start(t, desk);
      await _tap(t, find.text('Phone'));
      await _tap(t, _tab(1));
      desk.pending = Completer<void>();
      final mouse = await t.startGesture(
        t.getCenter(find.text('local.txt')),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveBy(const Offset(24, 0));
      await t.pump();
      await mouse.moveTo(t.getCenter(_tab(2)));
      await t.pump(const Duration(milliseconds: 800));
      expect(desk.lists.last['device'], _phone);
      await mouse.up();
      await mouse.removePointer();
      await t.pump();
      expect(desk.copies.single['to'], _phone);
      expect(desk.copies.single['toShare'], 'old');
      desk.pending!.complete();
      await t.pumpAndSettle();
      expect(find.text('doc-0.md'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
