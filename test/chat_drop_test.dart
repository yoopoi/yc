import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/bridge/drop_stub.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

final first = 'b' * 64, second = 'c' * 64;
final zone = find.byKey(const ValueKey('chat-drop-zone'));

Future<void> _tap(WidgetTester t, String label) async {
  await t.tap(find.text(label).last);
  await t.pumpAndSettle();
}

Future<List<J>> _show(WidgetTester t, {bool paper = false}) async {
  t.view.physicalSize = const Size(1260, 800);
  t.view.devicePixelRatio = 1;
  addTearDown(() {
    t.view.reset();
    display.value = (eink: false, power: false);
  });
  final sent = <J>[];
  Future<J> call(String op, J args) async {
    switch (op) {
      case 'state':
        return {
          'eink': paper,
          'devices': [
            {
              'id': 'a' * 64,
              'name': 'PC',
              'platform': 'Windows',
              'paired': true,
              'online': true,
              'self': true,
            },
            for (final id in [first, second])
              {
                'id': id,
                'name': id == first ? 'Pocket' : 'Tablet',
                'platform': 'Android',
                'paired': true,
                'online': id == first,
              },
          ],
        };
      case 'chatList':
        return {'messages': <J>[]};
      case 'chatDrop':
        sent.add(args);
        if (args['token'] == 'folder') {
          throw const FormatException('文件夹请通过文件管理发送');
        }
        return {'count': 3};
    }
    return {};
  }

  await t.pumpWidget(SyncDesk(call: call));
  await t.pumpAndSettle();
  await _tap(t, 'Pocket');
  return sent;
}

Future<void> _emit(
  WidgetTester t,
  String kind, {
  int serial = 1,
  int count = 3,
  String token = 'token',
  Offset? position,
}) async {
  final point = position ?? t.getCenter(zone);
  debugDrop!(
    jsonEncode({
      'kind': kind,
      'count': count,
      'serial': serial,
      'x': point.dx,
      'y': point.dy,
      if (kind == 'drop') 'token': token,
    }),
  );
  await t.pumpAndSettle();
}

void main() {
  testWidgets('dropping into the pinned chat targets this device only', (
    t,
  ) async {
    final sent = await _show(t);
    await _tap(t, '我的本地');
    await _emit(t, 'over');
    expect(find.text('松开保存 3 个附件'), findsOneWidget);
    await _emit(t, 'prepare');
    await _emit(t, 'drop');
    expect(sent.single, {'device': 'a' * 64, 'token': 'token'});
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets(
    'Windows drop highlights the conversation and sends one claim ticket',
    (t) async {
      final sent = await _show(t);
      final entry = find.byType(CupertinoTextField).last;
      await t.enterText(entry, '草稿');
      await _emit(t, 'over');
      expect(find.text('松开发送 3 个附件'), findsOneWidget);
      expect(find.text('发送给 Pocket'), findsOneWidget);
      await _emit(t, 'prepare');
      await _emit(t, 'drop');
      expect(sent.single, {'device': first, 'token': 'token'});
      expect(find.text('发送给 Pocket'), findsNothing);
      expect(t.widget<CupertinoTextField>(entry).controller!.text, '草稿');
      await _emit(t, 'drop');
      expect(sent, hasLength(1));
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'late registration cannot be redirected to another chat or a device list',
    (t) async {
      final sent = await _show(t);
      await _emit(t, 'prepare');
      await _tap(t, 'Tablet');
      await _emit(t, 'drop');
      expect(sent, isEmpty);
      final listPoint = t.getCenter(find.text('Pocket').last);
      await _emit(t, 'prepare', position: listPoint);
      await _emit(t, 'drop', position: listPoint);
      expect(sent, isEmpty);
      await _emit(t, 'prepare');
      await _emit(t, 'drop');
      expect(sent.single, {'device': second, 'token': 'token'});
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'paper mode clears feedback on leave and handles limits and rejected folders',
    (t) async {
      final sent = await _show(t, paper: true);
      await _emit(t, 'over', count: 41);
      expect(find.text('每次最多发送 40 个文件'), findsOneWidget);
      await _emit(t, 'leave');
      expect(find.text('每次最多发送 40 个文件'), findsNothing);
      await _emit(t, 'prepare', count: 41);
      await _emit(t, 'drop', count: 41);
      expect(sent, isEmpty);
      await _emit(t, 'prepare');
      await _emit(t, 'drop', token: 'folder');
      expect(find.text('文件夹请通过文件管理发送'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
