import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/mesh.dart';
import 'package:sync_everything/engine/storage.dart';

// The host can see only its own endpoint as the guest's source, exactly as
// with an Android emulator behind NAT. Both instances use independent TLS.
class _Guest extends Desk {
  _Guest(super.native) : super(testing: true, port: 0);
  int? translatedPort;
  @override
  Json get hello => {
    ...super.hello,
    if (translatedPort != null) 'port': translatedPort,
  };
}

Future<void> _until(Future<bool> Function() predicate) async {
  final watch = Stopwatch()..start();
  while (!await predicate()) {
    if (watch.elapsed > const Duration(seconds: 10)) {
      fail('Reverse session did not settle');
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

void main() {
  late Directory root;
  late Desk host;
  late _Guest phone;
  final clips = <String, Json>{};
  Native platform(String name) => (operation, args) async {
    switch (operation) {
      case 'info':
        return {
          'platform': name,
          'root': p.join(root.path, name),
          'name': name,
        };
      case 'stats':
        return {'model': name};
      case 'clipboardRead':
        return clips[name];
      case 'clipboardWrite':
        clips[name] = args;
        return null;
      case 'save':
      case 'load':
        return null;
      default:
        throw UnsupportedError(operation);
    }
  };
  setUp(() async {
    clips.clear();
    root = await Directory.systemTemp.createTemp('syncdesk-nat-');
    host = Desk(platform('Windows'), testing: true, port: 0);
    phone = _Guest(platform('Android'));
    await Future.wait([host.start(), phone.start()]);
    phone.translatedPort = host.server!.port;
    phone.notice(host.hello, '127.0.0.1');
  });
  tearDown(() async {
    await Future.wait([phone.stop(), host.stop()]);
    final path = await root.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), path) &&
        p.basename(path).startsWith('syncdesk-nat-')) {
      await root.delete(recursive: true);
    }
  });
  Future<void> pair() async {
    await phone.pair(host.id, host.issuePin(phone.id));
    await _until(() async {
      await phone.check(host.id);
      return host.peers[phone.id]?['online'] == true &&
          host.peers[phone.id]?['reverse'] == true;
    });
    expect(host.peers[phone.id]!['stats']['model'], 'Android');
    expect(host.peers[phone.id]!['port'], host.server!.port);
    expect(phone.peers[host.id]!['reverse'], isNot(true));
  }

  test(
    'a phone can request confirmation over a one-way reachable link',
    () async {
      final invite = await phone.call('pairRequest', {'device': host.id});
      await _until(() async {
        final state = await phone.snapshot();
        if (state['pairOutgoing']?['status'] == 'error') {
          fail(state['pairOutgoing']['error']);
        }
        return (await host.snapshot())['pairRequests'].isNotEmpty;
      });
      final pending = (await host.snapshot())['pairRequests'].single;
      expect(pending['code'], invite['code']);
      expect(host.trusted, isEmpty);
      await host.call('pairAnswer', {
        'device': phone.id,
        'request': pending['request'],
        'accept': true,
      });
      await _until(() async {
        await phone.check(host.id);
        return host.peers[phone.id]?['online'] == true &&
            host.peers[phone.id]?['reverse'] == true;
      });
      expect(await host.entries(phone.id, ''), isEmpty);
      expect(host.trusted[phone.id]['write'], false);
      expect(phone.trusted[host.id]['write'], false);
    },
  );

  test(
    'host pulls from a reverse-only phone without enabling remote write',
    () async {
      await pair();
      clips['Android'] = {'kind': 'text', 'text': '回连测试'};
      await host.call('clipboardPull', {'device': phone.id});
      expect(clips['Windows'], clips['Android']);
      expect(phone.trusted[host.id]['write'], isFalse);
    },
  );

  if (const bool.fromEnvironment('REVERSE_SOAK')) {
    test(
      'periodic polling replenishes expired standby sockets without manual refresh',
      () async {
        await phone.pair(host.id, host.issuePin());
        await _until(() async => host.peers[phone.id]?['online'] == true);
        await Future<void>.delayed(const Duration(seconds: 21));
        expect(host.peers[phone.id]?['reverse'], isTrue);
        expect(host.peers[phone.id]?['online'], isTrue);
        expect(await host.entries(phone.id, ''), isEmpty);
      },
      timeout: const Timeout(Duration(seconds: 40)),
    );
  }

  test(
    'separately paired NAT guest serves directories, ranges and files back to host',
    () async {
      await pair();
      final bytes = List.generate(256 * 1024 + 23, (i) => i % 251);
      await File(
        p.join(phone.share.root.path, 'guest.bin'),
      ).writeAsBytes(bytes);
      final item = (await host.entries(phone.id, '')).single;
      final range = await host.request(
        phone.id,
        'file',
        path: 'guest.bin',
        range: 'bytes=32-63',
      );
      expect(range.statusCode, 206);
      expect(await range.expand((b) => b).toList(), bytes.sublist(32, 64));
      await host.call('transfer', {...item, 'device': phone.id});
      await _until(
        () async =>
            (await host.snapshot())['tasks'].first['state'] != 'running',
      );
      expect((await host.snapshot())['tasks'].first['state'], 'complete');
      expect(
        await File(p.join(host.share.root.path, 'guest.bin')).readAsBytes(),
        bytes,
      );
      expect((await phone.entries(host.id, '')).single['name'], 'guest.bin');
      await expectLater(
        host.change(phone.id, 'mkdir', 'test'),
        throwsFormatException,
      );
      await phone.call('grant', {'device': host.id, 'write': true});
      await host.change(phone.id, 'mkdir', 'test');
      expect((await host.entries(phone.id, '')).length, 2);
      await host.forget(phone.id);
      await expectLater(host.entries(phone.id, ''), throwsFormatException);
      expect(host.needsReverse(phone.id), isFalse);
    },
  );

  test('two active transfers do not prevent a reverse heartbeat', () async {
    await pair();
    await _until(() async {
      await phone.check(host.id);
      return !host.needsReverse(phone.id);
    });
    final bytes = List<int>.filled(1024 * 1024, 77);
    await File(p.join(phone.share.root.path, 'movie.mp4')).writeAsBytes(bytes);
    final transfers = await Future.wait(
      List.generate(
        2,
        (_) => host.request(phone.id, 'file', path: 'movie.mp4'),
      ),
    );
    await host.check(phone.id).timeout(const Duration(seconds: 2));
    expect(host.peers[phone.id]?['online'], isTrue);
    await Future.wait(
      transfers.map((response) async {
        expect(response.statusCode, 200);
        expect(
          await response.fold<int>(0, (sum, chunk) => sum + chunk.length),
          bytes.length,
        );
      }),
    );
  });

  test(
    'foreground exit revokes reverse channels and a new direct endpoint wins',
    () async {
      await pair();
      await phone.setActive(false);
      await host.check(phone.id);
      expect(host.peers[phone.id]!['online'], isFalse);
      await phone.setActive(true);
      await _until(() async {
        await phone.check(host.id);
        return host.peers[phone.id]?['reverse'] == true &&
            host.peers[phone.id]?['online'] == true;
      });
      phone.translatedPort = null;
      host.notice(phone.hello, '127.0.0.1');
      await _until(() async => host.peers[phone.id]?['reverse'] != true);
      expect(host.peers[phone.id]!['port'], phone.server!.port);
      expect(await host.entries(phone.id, ''), isEmpty);
      expect(host.needsReverse(phone.id), isFalse);
    },
  );

  test(
    'a Bluetooth-bound PIN is restricted to the expected device identity',
    () async {
      final pin = host.issuePin(host.id);
      await expectLater(phone.pair(host.id, pin), throwsFormatException);
      expect(host.trusted, isEmpty);
      expect(host.needsReverse(phone.id), isFalse);
      phone.translatedPort = null;
      await phone.pair(host.id, host.issuePin());
      expect(host.trusted.containsKey(phone.id), isTrue);
    },
  );
}
