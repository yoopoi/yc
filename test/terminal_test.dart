import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/terminal/ssh_link.dart';
import 'package:sync_everything/terminal/terminal.dart';
import 'package:xterm/xterm.dart';

typedef _Json = Map<String, dynamic>;
final _peer = 'e' * 64;

// Widget tests run on the fake frame clock. Supply a real in-memory key made
// outside of that clock, keeping the actual connect/stop implementation.
class _TestLink extends SshLink {
  _TestLink(this.key);
  final SSHKeyPair key;
  @override
  Future<SSHKeyPair> createIdentity() async => key;
}

class _DemoLink extends SshLink {
  final exit = Completer<int?>();
  final input = <String>[];

  @override
  Future<int?> run({
    required String deviceId,
    required TerminalCall call,
    required void Function() onReady,
  }) async {
    terminal.onOutput = input.add;
    onReady();
    return exit.future;
  }

  @override
  void close() {
    super.close();
    if (!exit.isCompleted) exit.complete(null);
  }
}

class _Bridge {
  final pending = Completer<_Json>();
  final opened = <_Json>[], stopped = <_Json>[];

  Future<_Json> call(String op, _Json args) async {
    if (op == 'terminalConnect') {
      opened.add(args);
      return pending.future;
    }
    if (op == 'terminalStop') {
      stopped.add(args);
      return {};
    }
    throw StateError(op);
  }

  void checkStop() {
    expect(stopped.single, {
      'device': _peer,
      'session': opened.single['session'],
    });
  }
}

void main() {
  late SSHKeyPair identity;
  setUpAll(() async {
    identity = await SshLink().createIdentity();
  });

  Future<_Bridge> render(
    WidgetTester t, {
    bool allowed = true,
    _DemoLink? demo,
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(360, 740);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final bridge = _Bridge();
    await t.pumpWidget(
      CupertinoApp(
        home: TerminalPage(
          deviceName: 'Windows PC',
          deviceId: _peer,
          allowed: allowed,
          call: bridge.call,
          createLink: () => demo ?? _TestLink(identity),
        ),
      ),
    );
    await t.pump();
    return bridge;
  }

  test(
    'fresh P-256 SSH identities expose only an RFC 4253 public key',
    () async {
      final first = SshLink(), second = SshLink();
      final pair = await first.createIdentity();
      expect(pair.name, 'ecdsa-sha2-nistp256');
      final blob = pair.toPublicKey().encode();
      expect(blob, hasLength(104));
      expect(blob, isNot(orderedEquals(identity.toPublicKey().encode())));
      expect(first.sessionId, matches(RegExp(r'^[a-f0-9]{64}$')));
      expect(second.sessionId, isNot(first.sessionId));
      final link = _TestLink(pair);
      final bridge = _Bridge();
      final done = link.run(
        deviceId: _peer,
        call: bridge.call,
        onReady: () => fail('not connected'),
      );
      await Future<void>.delayed(Duration.zero);
      expect(bridge.opened.single, {
        'device': _peer,
        'session': link.sessionId,
        'publicKey': base64.encode(blob),
      });
      link.close();
      bridge.checkStop();
      bridge.pending.completeError(const FormatException('已取消'));
      await expectLater(done, throwsFormatException);
      await expectLater(
        link.run(deviceId: _peer, call: bridge.call, onReady: () {}),
        throwsFormatException,
      );
      bridge.checkStop();
    },
  );

  test('the exact session host fingerprint is required', () {
    final digest = sha256.convert(identity.toPublicKey().encode());
    final trusted = 'SHA256:${base64.encode(digest.bytes).replaceAll('=', '')}';
    final actual = utf8.encode(trusted);
    expect(matchesTerminalHost(trusted, actual), isTrue);
    for (final wrong in [
      '$trusted=',
      '$trusted\n',
      trusted.toLowerCase(),
      'SHA256:short',
      '',
    ]) {
      expect(matchesTerminalHost(wrong, actual), isFalse);
      expect(matchesTerminalHost(trusted, utf8.encode(wrong)), isFalse);
    }
    expect(
      matchesTerminalHost(trusted, Uint8List(50)..fillRange(0, 50, 255)),
      isFalse,
    );
    expect(connectionError(SSHHostkeyError('mismatch')), contains('指纹不一致'));
  });

  test(
    'a tunnel delivered after cancellation is destroyed without using it',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final received = server.first;
      final local = await Socket.connect(server.address, server.port);
      final remote = await received;
      addTearDown(local.destroy);
      addTearDown(remote.destroy);
      final link = _TestLink(identity);
      final bridge = _Bridge();
      final result = link.run(
        deviceId: _peer,
        call: bridge.call,
        onReady: () => fail('cancelled'),
      );
      await Future<void>.delayed(Duration.zero);
      link.close();
      bridge.pending.complete({'socket': local, 'fingerprint': 'missing'});
      expect(await result, isNull);
      expect(await remote.isEmpty.timeout(const Duration(seconds: 2)), isTrue);
      bridge.checkStop();
    },
  );

  test(
    'clipboard and IME reject control sequences before writing to the PTY',
    () {
      final sent = <String>[];
      final terminal = ShellTerminal()..onOutput = sent.add;
      terminal.paste('echo hello');
      terminal.paste('echo hello\r\n');
      terminal.paste('\x1b[200~foo');
      terminal.textInput('bad\u2028line');
      terminal.textInput('two\ncommands');
      terminal.textInput('Z' * 8193);
      terminal.keyInput(TerminalKey.enter);
      expect(sent, ['echo hello', '\r']);
    },
  );

  testWidgets(
    'opening an authorized PC connects once, cancel stops the session',
    (t) async {
      final bridge = await render(t);
      expect(bridge.opened, hasLength(1));
      expect(find.byType(CupertinoTextField), findsNothing);
      expect(find.textContaining('正在建立加密连接'), findsOneWidget);
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      bridge.checkStop();
      bridge.pending.completeError(const FormatException('迟到的错误'));
      await t.pumpAndSettle();
      expect(find.textContaining('迟到的错误'), findsNothing);
      expect(find.text('重新连接'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
      bridge.checkStop();
    },
  );

  testWidgets('missing permission shows instructions and supports retry', (
    t,
  ) async {
    final bridge = await render(t, allowed: false);
    expect(bridge.opened, isEmpty);
    expect(find.textContaining('允许远程终端'), findsOneWidget);
    await t.tap(find.text('已授权，连接终端'));
    await t.pump();
    expect(bridge.opened, hasLength(1));
    bridge.pending.completeError(const FormatException('电脑未允许此设备使用终端'));
    await t.pumpAndSettle();
    expect(find.text('电脑未允许此设备使用终端'), findsOneWidget);
    expect(find.text('重新连接'), findsOneWidget);
    bridge.checkStop();
  });

  testWidgets('closing the page during startup cancels exactly once', (
    t,
  ) async {
    final bridge = await render(t);
    await t.pumpWidget(const SizedBox.shrink());
    bridge.pending.completeError(const FormatException('已取消'));
    await t.pump();
    bridge.checkStop();
    expect(t.takeException(), isNull);
  });

  testWidgets('backgrounding cancels a pending bridge without auto reconnect', (
    t,
  ) async {
    final bridge = await render(t);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    bridge.pending.completeError(const FormatException('已取消'));
    await t.pumpAndSettle();
    bridge.checkStop();
    expect(find.textContaining('应用已转入后台'), findsOneWidget);
  });

  testWidgets(
    'interactive terminal sends PTY control keys and closes on background',
    (t) async {
      final demo = _DemoLink();
      await render(t, demo: demo);
      await t.pumpAndSettle();
      expect(find.byType(TerminalView), findsOneWidget);
      await t.tap(find.text('Ctrl+C'));
      await t.tap(find.text('Tab'));
      await t.tap(find.text('Esc'));
      expect(demo.input, ['\x03', '\t', '\x1b']);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(demo.exit.isCompleted, isTrue);
      expect(find.byType(TerminalView), findsNothing);
      expect(find.textContaining('应用已转入后台'), findsOneWidget);
    },
  );

  testWidgets('the exit status and scrollback remain visible until dismissed', (
    t,
  ) async {
    final demo = _DemoLink();
    await render(t, demo: demo);
    demo.exit.complete(7);
    await t.pumpAndSettle();
    expect(find.textContaining('退出码 7'), findsOneWidget);
    expect(t.widget<TerminalView>(find.byType(TerminalView)).readOnly, isTrue);
    await t.tap(find.text('关闭'));
    await t.pumpAndSettle();
    expect(find.byType(TerminalView), findsNothing);
  });
}
