import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/storage.dart';
import 'package:sync_everything/terminal/ssh_link.dart';
import 'package:xterm/xterm.dart';

import 'drop_fixture.dart';

// Start the packaged SSH/ConPTY implementation in a separate Node process.
// The test only supplies this stdio adapter in place of Electron's native RPC.
const _bridge = r'''
const terminal = require('./terminal.cjs');
const input = require('node:readline').createInterface({ input: process.stdin });
(async () => {
  try {
    for await (const line of input) {
      const { op, args } = JSON.parse(line);
      try {
        const value = op === 'terminalStart'
          ? await terminal.start(args)
          : terminal.stop(args);
        console.log(JSON.stringify({ value }));
      } catch (error) {
        console.log(JSON.stringify({ error: error.message }));
      }
    }
  } finally {
    terminal.close();
  }
})();
''';

class _Desktop extends DropNode {
  _Desktop(Directory root, this.bridge) : super(root, 'Windows') {
    output = StreamIterator(
      bridge.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    bridge.stderr.transform(utf8.decoder).listen(printOnFailure);
  }
  final Process bridge;
  late final StreamIterator<String> output;
  final keys = <String>[];
  final stopped = <String>[];

  @override
  Future<dynamic> native(String op, Json args) async {
    if (op != 'terminalStart' && op != 'terminalStop') {
      return super.native(op, args);
    }
    if (op == 'terminalStart') keys.add(args['publicKey']);
    bridge.stdin.writeln(jsonEncode({'op': op, 'args': args}));
    if (!await output.moveNext().timeout(const Duration(seconds: 10))) {
      throw StateError('Unexpected end of terminal bridge output');
    }
    final response = jsonDecode(output.current);
    if (response['error'] != null) throw FormatException(response['error']);
    if (op == 'terminalStop') stopped.add(args['session']);
    return response['value'];
  }

  Future<void> shutdown() async {
    await bridge.stdin.close();
    try {
      await bridge.exitCode.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      bridge.kill();
      await bridge.exitCode;
    }
    await output.cancel();
  }
}

void main() {
  if (!Platform.isWindows ||
      !const bool.fromEnvironment('TERMINAL_INTEGRATION')) {
    return;
  }

  test(
    'paired TLS channel carries a pinned SSH PTY and revocation closes it',
    () async {
      final box = await Directory.systemTemp.createTemp('syncdesk-pty-test-');
      addTearDown(() async {
        final path = await box.resolveSymbolicLinks();
        if (p.isWithin(
              await Directory.systemTemp.resolveSymbolicLinks(),
              path,
            ) &&
            p.basename(path).startsWith('syncdesk-pty-test-')) {
          await box.delete(recursive: true);
        }
      });
      final node = await Process.start(
        'node',
        ['-e', _bridge],
        workingDirectory: Directory('desktop').absolute.path,
        environment: {
          for (final key in ['APPDATA', 'LOCALAPPDATA', 'HOME', 'USERPROFILE'])
            key: box.path,
        },
      );
      final pc = _Desktop(Directory(p.join(box.path, 'desktop')), node);
      final phone = DropNode(Directory(p.join(box.path, 'phone')), 'Android');
      addTearDown(pc.shutdown);
      await Future.wait([pc.start(), phone.start()]);
      addTearDown(() async {
        await Future.wait([pc.desk.stop(), phone.desk.stop()]);
      });
      for (final device in [pc, phone]) {
        expect(device.desk.server!.address.isLoopback, isTrue);
      }
      await phone.pair(pc);
      Future<void> grant(bool enabled) async {
        await pc.desk.call('terminalGrant', {
          'device': phone.id,
          'enabled': enabled,
        });
        await awaitDrop(() async {
          await phone.desk.check(pc.id);
          return phone.desk.peers[pc.id]?['stats']?['terminalAllowed'] ==
              enabled;
        });
      }

      Future<void> denied() async {
        final link = SshLink();
        await expectLater(
          link.run(
            deviceId: pc.id,
            call: phone.desk.call,
            onReady: () => fail('Terminal ready before grant'),
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'reason',
              contains('允许远程终端'),
            ),
          ),
        );
      }

      await denied();
      printOnFailure('Initial permission check passed.');
      expect(pc.keys, isEmpty);
      await grant(true);

      // The host must match the exact key pinned in the authenticated response.
      final mismatch = SshLink();
      await expectLater(
        mismatch.run(
          deviceId: pc.id,
          call: (op, args) async {
            final value = await phone.desk.call(op, args);
            if (op == 'terminalConnect') {
              value['fingerprint'] = 'SHA256:${'a' * 43}';
            }
            return value;
          },
          onReady: () => fail('Accepted incorrect host key'),
        ),
        throwsA(isA<SSHHostkeyError>()),
      );
      await awaitDrop(() async => pc.stopped.contains(mismatch.sessionId));
      printOnFailure('Rejected the wrong host key.');
      await Future<void>.delayed(const Duration(milliseconds: 1100));

      final link = SshLink();
      addTearDown(link.close);
      final ready = Completer<void>();
      final completed = link.run(
        deviceId: pc.id,
        call: phone.desk.call,
        onReady: ready.complete,
      );
      Object? failure;
      final exit = completed.then<void>(
        (_) {},
        onError: (Object error) {
          if (!ready.isCompleted) ready.completeError(error);
          failure = error;
        },
      );
      await ready.future.timeout(const Duration(seconds: 15));
      printOnFailure('SSH shell is ready.');
      expect(
        (await pc.desk.snapshot())['terminalSession']['session'],
        link.sessionId,
      );
      expect(pc.keys, hasLength(2));
      expect(pc.keys.toSet(), hasLength(2));
      expect(pc.desk.trusted[phone.id]['write'], isFalse);

      // Compute the marker in PowerShell so echoing the typed line cannot pass.
      final screen = link.terminal;
      Future<void> waitForOutput(String text) => awaitDrop(() async {
        if (failure != null) throw failure!;
        return screen.buffer.getText().contains(text);
      });
      await waitForOutput('PS ');
      printOnFailure('Prompt received.');
      screen.textInput("Write-Output ('SYNC' + 'DESK_PTY_OK')");
      screen.keyInput(TerminalKey.enter);
      await waitForOutput('SYNCDESK_PTY_OK');
      expect(failure, isNull);
      printOnFailure('Marker received.');
      await grant(false);
      await exit.timeout(const Duration(seconds: 6));
      await awaitDrop(() async => pc.stopped.contains(link.sessionId));
      expect((await pc.desk.snapshot())['terminalSession'], isNull);
      expect(screen.onOutput, isNull);
      await denied();
      expect(pc.keys, hasLength(2));
    },
    timeout: const Timeout(Duration(seconds: 75)),
  );
}
