import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

final _local = 'a' * 64, _peer = 'b' * 64;

class _App {
  _App({this.desktop = false});
  final bool desktop;
  bool paired = false;
  bool terminalAllowed = false;
  bool autoReceive = true;
  J? terminalSession;
  bool unsupported = false;
  final ops = <(String, J)>[];
  final incoming = <J>[];
  J? outgoing;

  J get other => {
    'id': _peer,
    'platform': desktop ? 'Android' : 'Windows',
    'name': desktop ? 'Pocket' : 'Workstation',
    'online': paired,
    'paired': paired,
    'terminalAllowed': terminalAllowed,
    'autoReceive': autoReceive,
  };

  J invitation(String request, String code) => {
    ...other,
    'request': request,
    'code': code,
    'until': DateTime.now().millisecondsSinceEpoch + 120000,
  };

  Future<J> call(String op, J args) async {
    if (op != 'state') ops.add((op, args));
    switch (op) {
      case 'state':
        return {
          'pairRequests': [...incoming],
          'terminalSession': terminalSession,
          'pairOutgoing': outgoing == null ? null : {...outgoing!},
          'devices': [
            {
              'id': _local,
              'self': true,
              'platform': desktop ? 'Windows' : 'Android',
              'name': 'Local',
              'online': true,
              'paired': true,
            },
            other,
          ],
        };
      case 'pairRequest':
        if (unsupported) throw const FormatException('旧版设备');
        final sent = invitation('m', '012345');
        outgoing = {...sent, 'status': 'pending'};
        return sent;
      case 'pairAnswer':
        incoming.clear();
        paired = args['accept'];
        terminalAllowed = args['terminal'] == true;
      case 'terminalGrant':
        terminalAllowed = args['enabled'];
      case 'terminalStop':
        terminalSession = null;
      case 'autoReceive':
        autoReceive = args['enabled'];
      case 'pairCancel':
        outgoing = null;
      case 'pair':
        paired = true;
    }
    return {};
  }
}

Future<void> _show(WidgetTester t, _App app) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = app.desktop
      ? const Size(1200, 840)
      : const Size(340, 640);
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

Future<void> _poll(WidgetTester t) async {
  await t.pump(const Duration(seconds: 2));
  await t.pumpAndSettle();
}

void main() {
  const grant = '允许这台手机使用远程终端';
  testWidgets('PC can opt into terminal access while sending a request', (
    t,
  ) async {
    final app = _App(desktop: true);
    await _show(t, app);
    await _tap(t, '配对此设备');
    expect(find.text(grant), findsOneWidget);
    expect(find.textContaining('共享目录以外'), findsOneWidget);
    final control = find.byType(CupertinoSwitch);
    expect(t.widget<CupertinoSwitch>(control).value, isFalse);
    await t.tap(control);
    await t.pumpAndSettle();
    expect(app.ops.last.$1, 'terminalGrant');
    expect(app.ops.last.$2, {'device': _peer, 'enabled': true, 'request': 'm'});
    await _tap(t, '取消');
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'terminal access can be enabled, revoked and stopped while a modal is open',
    (t) async {
      final app = _App(desktop: true);
      await _show(t, app);
      app.incoming.add(app.invitation('p', '999777'));
      await _poll(t);
      await t.tap(find.byType(CupertinoSwitch));
      await t.pumpAndSettle();
      expect(app.ops, isEmpty);
      await _tap(t, '直接连接');
      expect(app.ops.single.$2, {
        'device': _peer,
        'request': 'p',
        'accept': true,
        'terminal': true,
      });
      await _tap(t, 'Pocket');
      await t.drag(find.byType(ListView).last, const Offset(0, -780));
      await t.pumpAndSettle();
      final access = find.byType(CupertinoSwitch).last;
      await t.ensureVisible(access);
      await t.pumpAndSettle();
      expect(t.widget<CupertinoSwitch>(access).value, isTrue);
      await t.tap(access);
      await t.pumpAndSettle();
      expect(app.ops.last.$1, 'terminalGrant');
      expect(app.ops.last.$2, {'device': _peer, 'enabled': false});
      await _tap(t, '自动接收文件');
      expect(app.ops.last.$1, 'autoReceive');
      expect(app.ops.last.$2, {'device': _peer, 'enabled': false});
      await _tap(t, '我的设备');
      await _tap(t, '添加设备');
      app.terminalSession = {
        'status': 'active',
        'device': _peer,
        'name': 'Pocket',
        'session': 'c' * 64,
      };
      await _poll(t);
      expect(find.textContaining('远程终端已连接'), findsOneWidget);
      expect(find.text('输入 IP 地址'), findsOneWidget);
      await _tap(t, '断开');
      expect(app.ops.last.$1, 'terminalStop');
      expect(app.ops.last.$2, {'device': _peer, 'session': 'c' * 64});
      expect(find.textContaining('远程终端已连接'), findsNothing);
      expect(find.text('输入 IP 地址'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('phone starts a direct request and closes after confirmation', (
    t,
  ) async {
    final app = _App();
    await _show(t, app);
    await _tap(t, '配对此设备');
    expect(app.ops.single.$1, 'pairRequest');
    expect(app.ops.single.$2, {'device': _peer});
    expect(find.text('012345'), findsOneWidget);
    expect(find.text('等待对方同意'), findsOneWidget);
    expect(find.byType(CupertinoTextField), findsNothing);
    app.outgoing!['status'] = 'paired';
    app.paired = true;
    await _poll(t);
    expect(find.text('等待对方同意'), findsNothing);
    expect(find.text('浏览文件'), findsOneWidget);
    expect(app.ops.last.$1, 'pairCancel');
    expect(app.ops.last.$2, {'device': _peer, 'request': 'm'});
    await t.pumpWidget(const SizedBox.shrink());
  });

  for (final accept in [true, false]) {
    testWidgets(
      'incoming request on ${accept ? 'desktop' : 'phone'} requires explicit answer',
      (t) async {
        final app = _App(desktop: accept);
        await _show(t, app);
        app.incoming.add(app.invitation('p', '007456'));
        await _poll(t);
        await _poll(t);
        expect(find.text('连接请求'), findsOneWidget);
        expect(find.text('007456'), findsOneWidget);
        expect(find.textContaining('整个共享目录'), findsOneWidget);
        expect(app.ops, isEmpty);
        await _tap(t, accept ? '直接连接' : '拒绝');
        expect(app.ops.single.$1, 'pairAnswer');
        expect(app.ops.single.$2, {
          'device': _peer,
          'request': 'p',
          'accept': accept,
          if (accept) 'terminal': false,
        });
        await _poll(t);
        expect(find.text('连接请求'), findsNothing);
        expect(app.paired, accept);
        await t.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'incoming request replaces the device picker and respects withdrawal',
    (t) async {
      final app = _App(desktop: true);
      await _show(t, app);
      await _tap(t, '添加设备');
      app.incoming.add(app.invitation('p', '577997'));
      await _poll(t);
      expect(find.text('连接请求'), findsOneWidget);
      expect(find.text('输入 IP 地址'), findsNothing);
      expect(find.text('577997'), findsOneWidget);
      app.incoming.clear();
      await _poll(t);
      expect(find.text('直接连接'), findsNothing);
      expect(app.ops, isEmpty);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('requests never displace the IP entry dialog', (t) async {
    final app = _App(desktop: true);
    await _show(t, app);
    await _tap(t, '添加设备');
    await _tap(t, '输入 IP 地址');
    await t.enterText(find.byType(CupertinoTextField).last, '192.168.');
    app.incoming.add(app.invitation('p', '577997'));
    await _poll(t);
    expect(find.text('连接请求'), findsNothing);
    expect(find.text('192.168.'), findsOneWidget);
    await t.tap(find.byWidgetPredicate((w) => w is Hit && w.hint == '关闭').last);
    await t.pumpAndSettle();
    await _poll(t);
    expect(find.text('577997'), findsOneWidget);
    await _tap(t, '拒绝');
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'crossed requests use the same smaller request without stacking dialogs',
    (t) async {
      final app = _App(desktop: true);
      await _show(t, app);
      await _tap(t, '配对此设备');
      app.incoming.add(app.invitation('a', '099777'));
      await _poll(t);
      expect(app.ops.last.$1, 'pairCancel');
      expect(find.text('012345'), findsNothing);
      expect(find.text('099777'), findsOneWidget);
      await _tap(t, '直接连接');
      expect(app.ops.last.$2, {
        'device': _peer,
        'request': 'a',
        'accept': true,
        'terminal': false,
      });
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('decline, expiry, error and PIN fallback do not auto-pair', (
    t,
  ) async {
    final app = _App();
    await _show(t, app);
    for (final (status, message) in [
      ('declined', '对方已拒绝连接'),
      ('expired', '连接请求已过期'),
      ('error', '请升级对方客户端'),
    ]) {
      await _tap(t, '配对此设备');
      app.outgoing!.addAll({'status': status, 'error': message});
      await _poll(t);
      expect(find.text(message), findsOneWidget);
      expect(find.text('012345'), findsNothing);
      expect(app.paired, false);
      await _tap(t, status == 'error' ? '改用 8 位配对码' : '取消');
      expect(app.ops.last.$1, 'pairCancel');
      expect(app.ops.last.$2, {'device': _peer, 'request': 'm'});
    }
    await t.enterText(find.byType(CupertinoTextField).last, '12345678');
    await _tap(t, '确定');
    expect(app.ops.last.$1, 'pair');
    expect(app.ops.last.$2, {'device': _peer, 'pin': '12345678'});
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('legacy RPC failure still opens the PIN entry', (t) async {
    final app = _App()..unsupported = true;
    await _show(t, app);
    await _tap(t, '配对此设备');
    expect(find.textContaining('旧版设备'), findsOneWidget);
    expect(find.text('已输入 0 / 8 位'), findsOneWidget);
    expect(app.ops.single.$1, 'pairRequest');
    await t.pumpWidget(const SizedBox.shrink());
  });
}
