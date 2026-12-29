import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart' show kTertiaryButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

J _peer(String key, String name, {bool online = true, bool paired = true}) => {
  'id': key * 64,
  'name': name,
  'platform': 'Windows',
  'paired': paired,
  'online': online,
  'host': '192.168.1.8',
  'stats': <String, dynamic>{},
};

class _App {
  final peers = <J>[];
  final shared = <J>[];
  final sharedActions = <(String, J)>[];
  final jobs = <J>[];
  String? sharedError;
  bool rejectShared = false;
  final listed = <String>[];
  bool paper = false;
  String root = 'share';
  J? sent, paired;
  Completer<void>? sending;
  String? pin;
  int closed = 0;

  Future<J> call(String op, J args) async {
    switch (op) {
      case 'state':
        return {
          'theme': 'dark',
          'eink': paper,
          'devices': [
            {..._peer('a', 'Phone'), 'self': true, 'platform': 'Android'},
            for (final peer in peers) J.of(peer),
          ],
          'tasks': jobs,
          'sharedFiles': shared.map(J.of).toList(),
          'sharedError': sharedError,
          'offers': [],
          'networks': [],
          'root': root,
          'pin': pin,
        };
      case 'list':
        listed.add(args['device'] as String);
        return {
          'entries': [
            {
              'name': 'notes.md',
              'path': 'notes.md',
              'dir': false,
              'size': 11,
              'time': 1,
            },
          ],
        };
      case 'sendMany':
        sent = args;
        await sending?.future;
      case 'sendShared':
      case 'dismissShared':
        sharedActions.add((op, args));
        if (rejectShared) throw const FormatException('暂时无法加入发送队列');
        shared.removeWhere((f) => args['paths'].contains(f['path']));
      case 'pin':
        pin = '00001234';
        return {'pin': pin};
      case 'endPin':
        ++closed;
        pin = null;
      case 'pair':
        paired = args;
        peers.single.addAll({'online': true, 'paired': true});
    }
    return {};
  }
}

Future<void> _show(WidgetTester t, _App app, {bool desktop = false}) async {
  t.view.physicalSize = desktop ? const Size(1200, 840) : const Size(340, 560);
  t.view.devicePixelRatio = 1;
  addTearDown(() {
    t.view.reset();
    display.value = (eink: false, power: false);
    appearance.value = 'system';
  });
  await t.pumpWidget(SyncDesk(call: app.call, home: Workspace(call: app.call)));
  await t.pumpAndSettle();
}

Future<void> _tap(WidgetTester t, String name) async {
  final target = find.text(name).last;
  await t.ensureVisible(target);
  await t.pumpAndSettle();
  await t.tap(target);
  await t.pumpAndSettle();
}

Future<void> _add(WidgetTester t) async {
  await t.tap(find.text('添加设备').hitTestable());
  await t.pumpAndSettle();
}

J _file(String name) => {
  'name': name,
  'path': 'shared/$name',
  'size': 133,
  'dir': false,
};

Future<void> _tick(WidgetTester t) async {
  await t.pump(const Duration(seconds: 2));
  await t.pump(const Duration(seconds: 1));
  await t.pumpAndSettle();
}

Future<void> _close(WidgetTester t) async {
  await t.tap(find.byWidgetPredicate((w) => w is Hit && w.hint == '关闭').last);
  await t.pumpAndSettle();
}

void main() {
  Finder tab(int n) => find.byKey(ValueKey('file-tab-$n'));

  testWidgets('Android share queues one batch for selected paired peers', (
    t,
  ) async {
    final app = _App();
    app.peers.addAll([
      _peer('b', 'PC'),
      _peer('c', 'Tablet', online: false),
      _peer('d', 'Unknown', paired: false),
    ]);
    app.shared.addAll([_file('drawing.dxf'), _file('photo.jpg')]);
    await _show(t, app);
    expect(find.text('发送到设备'), findsOneWidget);
    expect(find.text('drawing.dxf'), findsOneWidget);
    expect(find.text('photo.jpg'), findsOneWidget);
    expect(find.textContaining('双方上线后自动发送'), findsOneWidget);
    await _tap(t, '全选');
    await _tap(t, '发送给 2 台设备');
    final (op, args) = app.sharedActions.single;
    expect(op, 'sendShared');
    expect(args, {
      'devices': ['b' * 64, 'c' * 64],
      'paths': ['shared/drawing.dxf', 'shared/photo.jpg'],
    });
    await _tick(t);
    expect(find.text('发送到设备'), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('new shares wait behind dialogs and cancellation is scoped', (
    t,
  ) async {
    final app = _App()..peers.add(_peer('b', 'PC', online: false));
    await _show(t, app);
    await _add(t);
    app.shared.add(_file('one.zip'));
    await _tick(t);
    expect(find.text('输入 IP 地址'), findsOneWidget);
    expect(find.text('发送到设备'), findsNothing);
    await _close(t);
    await _tick(t);
    expect(find.text('one.zip'), findsOneWidget);
    app.shared.add(_file('two.abc'));
    await _tick(t);
    expect(find.text('two.abc'), findsNothing);
    await _close(t);
    expect(app.sharedActions.single.$1, 'dismissShared');
    expect(app.sharedActions.single.$2['paths'], ['shared/one.zip']);
    await _tick(t);
    expect(find.text('two.abc'), findsOneWidget);
    await _tap(t, '发送给 1 台设备');
    expect(app.sharedActions.last.$1, 'sendShared');
    expect(app.sharedActions.last.$2['paths'], ['shared/two.abc']);
    expect(app.sharedActions.last.$2['devices'], ['b' * 64]);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('share waits for pairing without trapping the user', (t) async {
    final app = _App()..shared.add(_file('notes.pdf'));
    await _show(t, app);
    expect(find.text('还没有配对设备'), findsOneWidget);
    await _tap(t, '添加设备');
    expect(find.text('输入 IP 地址'), findsOneWidget);
    await _close(t);
    await _tick(t);
    expect(find.text('发送到设备'), findsNothing);
    expect(find.text('1 个分享文件待发送'), findsOneWidget);
    expect(app.sharedActions, isEmpty);
    app.peers.add(_peer('b', 'PC'));
    await _tick(t);
    expect(find.text('发送到设备'), findsOneWidget);
    await _tap(t, '发送给 1 台设备');
    expect(app.sharedActions.single.$1, 'sendShared');
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('failed shares are retryable and import errors only show once', (
    t,
  ) async {
    final app = _App()
      ..sharedError = '无法读取所选文件'
      ..peers.add(_peer('b', 'PC'))
      ..rejectShared = true;
    await _show(t, app);
    expect(find.text('无法读取所选文件'), findsOneWidget);
    await _tick(t);
    await _tick(t);
    expect(find.text('无法读取所选文件'), findsNothing);
    app.shared.add(_file('retry.csv'));
    await _tick(t);
    await _tap(t, '发送给 1 台设备');
    await _tick(t);
    expect(find.text('发送到设备'), findsNothing);
    expect(find.text('1 个分享文件待发送'), findsOneWidget);
    app.rejectShared = false;
    await _tap(t, '继续');
    await _tap(t, '发送给 1 台设备');
    expect(app.sharedActions.map((e) => e.$1), ['sendShared', 'sendShared']);
    expect(app.shared, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('unpairing during share selection removes the recipient', (
    t,
  ) async {
    final app = _App()..shared.add(_file('notes.pdf'));
    app.peers.addAll([_peer('b', 'PC'), _peer('c', 'Tablet', online: false)]);
    await _show(t, app);
    await _tap(t, '全选');
    app.peers.first['paired'] = false;
    await _tick(t);
    expect(find.textContaining('已移除不可用的设备'), findsOneWidget);
    await _tap(t, '发送给 1 台设备');
    expect(app.sharedActions.single.$2['devices'], ['c' * 64]);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('unsent transfers wait for the peer and sent ones resume', (
    t,
  ) async {
    final app = _App()..peers.add(_peer('b', 'PC', online: false));
    final job = <String, dynamic>{
      'key': 'queue',
      'to': 'b' * 64,
      'outgoing': true,
      'state': 'reconnecting',
      'name': 'draft.md',
      'total': 128,
      'done': 0,
      'at': 12,
    };
    app.jobs.add(job);
    await _show(t, app);
    expect(find.text('1 项等待上线'), findsOneWidget);
    await _tap(t, '传输记录');
    expect(find.text('等待上线 · 上线后自动发送'), findsOneWidget);
    expect(find.textContaining('自动续传'), findsNothing);
    job['sent'] = true;
    await _tick(t);
    expect(find.textContaining('连接后自动续传'), findsOneWidget);
    job.addAll({
      'batch': 'one',
      'sharedRef': 'shared',
      'path': 'first/draft.md',
    });
    app.peers.add(_peer('c', 'Tablet', online: false));
    app.jobs.add({
      ...job,
      'key': 'second',
      'to': 'c' * 64,
      'sent': false,
      'path': 'second/draft.md',
    });
    await _tick(t);
    expect(find.textContaining('群发 1 项至 2 台设备'), findsOneWidget);
    expect(find.text('等待上线 · 上线后自动发送'), findsOneWidget);
    expect(find.textContaining('连接后自动续传'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('own identity never appears as a peer, including during search', (
    t,
  ) async {
    final app = _App();
    // A second entry with the same ID must not count as another device.
    app.peers.add(_peer('a', 'Duplicate'));
    await _show(t, app, desktop: true);
    expect(find.text('Phone'), findsOneWidget);
    expect(find.text('Duplicate'), findsNothing);
    expect(find.text('设备列表'), findsNothing);
    expect(find.text('发现附近设备'), findsOneWidget);
    expect(find.text('1 台已连接'), findsNothing);
    final search = find.byType(CupertinoTextField).first;
    await t.enterText(search, 'Phone');
    await t.pumpAndSettle();
    expect(find.text('没有匹配的设备'), findsOneWidget);
    await t.enterText(search, '');
    await t.pumpAndSettle();
    await _add(t);
    expect(find.text('附近设备 · 0'), findsOneWidget);
    expect(find.text('正在发现设备'), findsOneWidget);
    expect(find.text('Duplicate'), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('device picker shows paired online peers with live status', (
    t,
  ) async {
    final app = _App();
    app.peers.addAll([
      _peer('b', 'Tablet'),
      _peer('c', 'Sleeping', online: false),
    ]);
    await _show(t, app, desktop: true);
    await _add(t);
    expect(find.text('附近设备 · 1'), findsOneWidget);
    expect(find.text('正在发现设备'), findsNothing);
    expect(find.text('已连接').hitTestable(), findsOneWidget);
    expect(find.text('待配对'), findsNothing);
    expect(find.text('Sleeping').hitTestable(), findsNothing);
    expect(find.text('Phone').hitTestable(), findsNothing);
    await _tap(t, 'Tablet');
    expect(find.text('浏览文件'), findsOneWidget);
    expect(app.paired, isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('desktop lists nearby devices below paired devices', (t) async {
    final app = _App();
    app.peers.addAll([
      _peer('c', 'Nearby', paired: false, online: false),
      _peer('b', 'Paired'),
    ]);
    await _show(t, app, desktop: true);
    expect(find.text('1 台已连接 · 1 台待配对'), findsOneWidget);
    final nearby = find.text('Nearby').first;
    expect(t.getCenter(nearby).dx, lessThan(206));
    expect(
      t.getCenter(nearby).dy,
      greaterThan(t.getCenter(find.text('Paired').first).dy),
    );
    await t.tap(nearby);
    await t.pumpAndSettle();
    expect(find.text('与 Nearby 配对'), findsOneWidget);
    expect(find.text('CCCC  CCCC  CCCC'), findsOneWidget);
    expect(app.listed, isEmpty);
    expect(app.paired, isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'nearby rail opens pairing instead of an explorer tab, even when compact',
    (t) async {
      final app = _App()..paper = true;
      app.peers.add({
        ..._peer('b', 'Pocket', paired: false, online: false),
        'platform': 'Android',
      });
      await _show(t, app, desktop: true);
      expect(find.text('1 台待配对'), findsOneWidget);
      expect(find.text('0 台已连接'), findsNothing);
      await _tap(t, '文件管理');
      expect(find.text('待配对'), findsOneWidget);
      await t.tap(find.text('Pocket'), buttons: kTertiaryButton);
      await t.pumpAndSettle();
      expect(tab(2), findsNothing);
      await t.tap(find.byIcon(I.panelLeft));
      await t.pumpAndSettle();
      final compact = find.byWidgetPredicate(
        (w) => w is Hit && w.hint == '与 Pocket 配对',
      );
      await t.tap(compact);
      await t.pumpAndSettle();
      expect(find.text('BBBB  BBBB  BBBB'), findsOneWidget);
      expect(tab(2), findsNothing);
      expect(app.listed, isNot(contains('b' * 64)));
      await t.enterText(find.byType(CupertinoTextField).last, '00001234');
      await _tap(t, '确定');
      expect(app.paired, {'device': 'b' * 64, 'pin': '00001234'});
      expect(compact, findsNothing);
      expect(find.text('浏览文件'), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'confirming an old dialog cannot send the same path in a new share',
    (t) async {
      final app = _App();
      app.peers.add(_peer('b', 'Office'));
      await _show(t, app);
      await _tap(t, '发送文件');
      await _tap(t, 'notes.md');
      await _tap(t, '发送');
      app.root = 'new-share';
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      await _tap(t, '发送给 1 台设备');
      expect(app.sent, isNull);
      expect(find.text('文件位置已变化，请重新选择后发送'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a filter alone reserves a tab and changed selections survive queuing',
    (t) async {
      final app = _App()..sending = Completer<void>();
      app.peers.add(_peer('b', 'Office'));
      await _show(t, app, desktop: true);
      await _tap(t, '文件管理');
      final search = find.byType(CupertinoTextField).first;
      await t.enterText(search, 'absent');
      await t.pumpAndSettle();
      expect(find.text('notes.md'), findsNothing);
      await _tap(t, '我的设备');
      await _tap(t, '发送文件');
      expect(tab(2), findsOneWidget);
      await _tap(t, 'notes.md');
      await _tap(t, '发送');
      await _tap(t, '发送给 1 台设备');
      await _tap(t, 'notes.md');
      expect(find.text('已选 0 项'), findsOneWidget);
      app.sending!.complete();
      await t.pumpAndSettle();
      expect(find.text('已选 0 项'), findsOneWidget);
      await t.tap(tab(1));
      await t.pumpAndSettle();
      expect(t.widget<CupertinoTextField>(search).controller!.text, 'absent');
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'quick send keeps drafts separate and finishes on the originating tab',
    (t) async {
      final app = _App()..sending = Completer<void>();
      app.peers.addAll([_peer('b', 'Office'), _peer('c', 'Home')]);
      await _show(t, app, desktop: true);
      await _tap(t, 'Office');
      await _tap(t, '发送文件');
      await _tap(t, 'notes.md');
      final search = find.byType(CupertinoTextField).first;
      await t.enterText(search, 'notes');
      await t.pumpAndSettle();
      await _tap(t, '我的设备');
      await _tap(t, 'Home');
      await _tap(t, '发送文件');
      expect(tab(1), findsOneWidget);
      expect(tab(2), findsOneWidget);
      expect(find.text('已选 0 项'), findsOneWidget);
      expect(t.widget<CupertinoTextField>(search).controller!.text, isEmpty);
      await _tap(t, 'notes.md');
      await _tap(t, '发送');
      await _tap(t, '发送给 1 台设备');
      expect(app.sent?['devices'], ['c' * 64]);

      await t.tap(tab(1));
      await t.pumpAndSettle();
      app.sending!.complete();
      await t.pumpAndSettle();
      expect(find.text('已选 1 项'), findsOneWidget);
      expect(t.widget<CupertinoTextField>(search).controller!.text, 'notes');
      await _tap(t, '发送');
      await _tap(t, '发送给 1 台设备');
      expect(app.sent?['devices'], ['b' * 64]);
      await _tap(t, '文件管理');
      expect(find.text('已选 1 项'), findsNothing);
      await t.tap(tab(2));
      await t.pumpAndSettle();
      expect(find.text('已选 1 项'), findsNothing);
      await _tap(t, '我的设备');
      await _tap(t, '发送文件');
      expect(tab(3), findsNothing);
      expect(t.widget<CupertinoTextField>(search).controller!.text, isEmpty);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('deselecting a preferred recipient survives reopening', (
    t,
  ) async {
    final app = _App();
    app.peers.addAll([_peer('b', 'Office'), _peer('c', 'Home')]);
    await _show(t, app);
    await _tap(t, 'Office');
    await _tap(t, '发送文件');
    await _tap(t, 'notes.md');
    await _tap(t, '发送');
    await _tap(t, 'Office');
    expect(find.text('请选择接收设备'), findsOneWidget);
    final close = find
        .byWidgetPredicate((w) => w is Hit && w.hint == '关闭')
        .last;
    await t.tap(close);
    await t.pumpAndSettle();
    await _tap(t, '发送');
    expect(find.text('请选择接收设备'), findsOneWidget);
    await t.tap(close);
    await t.pumpAndSettle();
    app.peers.first['online'] = false;
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    await _tap(t, '发送');
    expect(find.text('接收设备 · 1 台在线'), findsOneWidget);
    expect(find.text('请选择接收设备'), findsOneWidget);
    expect(app.sent, isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'preferred offline recipient stays selected and select all includes offline peers',
    (t) async {
      final office = _peer('b', 'Office');
      final app = _App();
      app.peers.addAll([
        office,
        _peer('c', 'Home'),
        _peer('d', 'Unknown', paired: false),
        for (var i = 1; i < 8; i++) _peer('$i', 'Offline $i', online: false),
      ]);
      await _show(t, app);
      await _tap(t, 'Office');
      await _tap(t, '发送文件');
      await _tap(t, 'notes.md');
      office['online'] = false;
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      await _tap(t, '发送');
      expect(find.text('发送给 1 台设备').hitTestable(), findsOneWidget);
      expect(find.text('已选 1 项 · 1 台设备'), findsOneWidget);
      expect(find.textContaining('双方上线后自动发送'), findsOneWidget);
      expect(find.text('Unknown'), findsNothing);
      await _tap(t, 'Office');
      expect(find.text('请选择接收设备'), findsOneWidget);
      await _tap(t, '全选');
      final action = find.text('发送给 9 台设备');
      final y = t.getCenter(action).dy;
      await t.ensureVisible(find.text('Offline 7'));
      await t.pumpAndSettle();
      expect(t.getCenter(action).dy, y);
      await t.tap(action);
      await t.pumpAndSettle();
      expect(
        app.sent?['devices'],
        unorderedEquals([
          'b' * 64,
          'c' * 64,
          for (var i = 1; i < 8; i++) '$i' * 64,
        ]),
      );
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('an open local send dialog can queue files after disconnection', (
    t,
  ) async {
    final app = _App();
    app.peers.add(_peer('b', 'PC'));
    await _show(t, app);
    await _tap(t, '发送文件');
    await _tap(t, 'notes.md');
    await _tap(t, '发送');
    expect(find.text('发送给 1 台设备'), findsOneWidget);
    app.peers.single['online'] = false;
    await t.pump(const Duration(seconds: 2));
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(find.text('接收设备 · 0 台在线'), findsOneWidget);
    expect(find.textContaining('双方上线后自动发送'), findsOneWidget);
    await _tap(t, '发送给 1 台设备');
    expect(app.sent?['devices'], ['b' * 64]);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'pairing discovers new peers and accepts only eight digits above the keyboard',
    (t) async {
      final app = _App();
      await _show(t, app);
      await _add(t);
      expect(find.text('正在发现设备'), findsOneWidget);
      app.peers.add(_peer('b', 'Office', paired: false, online: false));
      await t.pump(const Duration(seconds: 2));
      await t.pump(const Duration(seconds: 1));
      await t.pumpAndSettle();
      await _tap(t, 'Office');
      expect(find.text('BBBB  BBBB  BBBB'), findsOneWidget);
      t.view.viewInsets = const FakeViewPadding(bottom: 265);
      await t.pumpAndSettle();
      final field = find.byType(CupertinoTextField).last;
      expect(field.hitTestable(), findsOneWidget);
      await t.enterText(field, '0000');
      await t.pumpAndSettle();
      expect(find.text('确定').hitTestable(), findsOneWidget);
      await _tap(t, '确定');
      expect(app.paired, isNull);
      await t.enterText(field, '0000 1234');
      await t.pumpAndSettle();
      await _tap(t, '确定');
      expect(app.paired, {'device': 'b' * 64, 'pin': '00001234'});
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'the e-ink pairing code stays accessible and is revoked on close',
    (t) async {
      final app = _App()..paper = true;
      await _show(t, app);
      await _add(t);
      expect(find.text('生成本机配对码').hitTestable(), findsOneWidget);
      await _tap(t, '生成本机配对码');
      expect(find.text('0000  1234'), findsOneWidget);
      expect(find.text('完成').hitTestable(), findsOneWidget);
      await _tap(t, '完成');
      expect(app.closed, 1);
      expect(app.pin, isNull);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
