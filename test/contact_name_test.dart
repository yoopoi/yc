import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

// The request and its commit are real. Only discard one acknowledgement.
class _Endpoint extends Desk {
  _Endpoint(super.native) : super(testing: true, port: 0);
  bool loseReply = false;
  final edits = <Json>[];

  @override
  Future<Json> remote(String key, String op, [Json? args]) async {
    if (op == 'contact-name' && args != null) edits.add(Json.of(args));
    final result = await super.remote(key, op, args);
    if (op == 'contact-name' && loseReply) {
      loseReply = false;
      throw const HttpException('lost acknowledgement');
    }
    return result;
  }
}

class _Node {
  _Node(this.root, this.platform);
  final Directory root;
  final String platform;
  late _Endpoint desk;
  String? saved;
  bool failIncomingCommit = false;
  String get id => desk.id;

  Future<void> start() async {
    desk = _Endpoint((op, args) async {
      switch (op) {
        case 'info':
          return {
            'name': platform,
            'platform': platform,
            'root': p.join(root.path, platform),
          };
        case 'load':
          return saved;
        case 'save':
          if (failIncomingCommit &&
              args['data'].contains('receivedNameRevision')) {
            throw const FileSystemException('mock storage error');
          }
          saved = args['data'];
          return null;
        case 'stats':
          return {'model': platform};
        default:
          throw UnsupportedError(op);
      }
    });
    await desk.start();
  }

  Future<void> restart() async {
    final initial = id;
    await desk.stop();
    await start();
    expect(id, initial);
  }

  Future<Json> rename(_Node other, Object? name) =>
      desk.call('renameContact', {'device': other.id, 'name': name});

  Future<void> reconnect(_Node other) async {
    await _until(() async {
      desk.notice(other.desk.hello, '127.0.0.1');
      other.desk.notice(desk.hello, '127.0.0.1');
      await Future.wait([desk.check(other.id), other.desk.check(id)]);
      return desk.peers[other.id]?['online'] == true &&
          other.desk.peers[id]?['online'] == true;
    });
  }

  Future<void> flush(_Node other) async {
    await _until(() async {
      await desk.refresh();
      return desk.trusted[other.id]['pendingName'] == null;
    });
  }
}

Future<void> _until(Future<bool> Function() check) async {
  final timer = Stopwatch()..start();
  while (!await check()) {
    if (timer.elapsed > const Duration(seconds: 10)) {
      fail('Timed out waiting for contact name synchronization');
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

void main() {
  late Directory root;
  late _Node pc, phone;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('syncdesk-contact-');
    pc = _Node(root, 'Windows');
    phone = _Node(root, 'Android');
    await Future.wait([pc.start(), phone.start()]);
    pc.desk.notice(phone.desk.hello, '127.0.0.1');
    await pc.desk.pair(phone.id, phone.desk.issuePin(pc.id));
    await pc.reconnect(phone);
  });

  tearDown(() async {
    await Future.wait([pc.desk.stop(), phone.desk.stop()]);
    final path = await root.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), path) &&
        p.basename(path).startsWith('syncdesk-contact-')) {
      await root.delete(recursive: true);
    }
  });

  test(
    'online simultaneous edits update app identities and survive restart',
    () async {
      final replies = await Future.wait([
        pc.rename(phone, '手机 📱'),
        phone.rename(pc, '书房电脑'),
      ]);
      expect(replies.every((r) => r['queued'] == false), isTrue);
      expect(pc.desk.name, '书房电脑');
      expect(phone.desk.hello['name'], '手机 📱');
      expect(pc.desk.peers[phone.id]?['name'], '手机 📱');
      expect(phone.desk.trusted[pc.id]['peer']['name'], '书房电脑');
      await phone.restart();
      expect(phone.desk.name, '手机 📱');
    },
  );

  test(
    'offline edits persist only the newest name and flush after reboot',
    () async {
      await phone.desk.setActive(false);
      await pc.desk.check(phone.id);
      expect((await pc.rename(phone, '旧名称'))['queued'], isTrue);
      expect((await pc.rename(phone, '新名称'))['queued'], isTrue);
      await pc.restart();
      expect(pc.desk.trusted[phone.id]['pendingName'], '新名称');
      expect(phone.desk.name, 'Android');
      await phone.desk.setActive(true);
      await pc.reconnect(phone);
      await pc.flush(phone);
      expect(phone.desk.name, '新名称');
      expect(pc.desk.edits.single['name'], '新名称');
      await pc.restart();
      expect(pc.desk.trusted[phone.id]['pendingName'], isNull);
    },
  );

  test(
    'lost reply replays the same revision and preserves later owner edits',
    () async {
      pc.desk.loseReply = true;
      expect((await pc.rename(phone, '对端改名'))['queued'], isTrue);
      expect(phone.desk.name, '对端改名');
      await phone.desk.call('name', {'name': '本机后来改名'});
      await phone.restart();
      await pc.reconnect(phone);
      await pc.flush(phone);
      expect(pc.desk.edits, hasLength(2));
      expect(pc.desk.edits.first, pc.desk.edits.last);
      expect(phone.desk.name, '本机后来改名');
      expect(pc.desk.peers[phone.id]?['name'], '本机后来改名');
    },
  );

  test(
    'an unsuccessful remote save rolls back and remains queued for retry',
    () async {
      phone.failIncomingCommit = true;
      expect((await pc.rename(phone, '平板'))['queued'], isTrue);
      expect(phone.desk.name, 'Android');
      phone.failIncomingCommit = false;
      await pc.flush(phone);
      expect(phone.desk.name, '平板');
    },
  );

  test(
    'invalid requests, MCP, old versions and revoked pairings cannot rename',
    () async {
      for (final value in [null, 1, '', '   ', '../a', 'x' * 81]) {
        await expectLater(pc.rename(phone, value), throwsFormatException);
        await expectLater(
          pc.desk.remote(phone.id, 'contact-name', {
            'name': value,
            'version': 1,
            'revision': 1,
          }),
          throwsFormatException,
        );
      }
      await expectLater(
        pc.desk.remote(phone.id, 'contact-name'),
        throwsFormatException,
      );
      await expectLater(pc.rename(pc, 'self'), throwsFormatException);
      await expectLater(
        pc.desk.mcpCall('renameContact', {
          'device': phone.id,
          'name': 'ignored',
        }),
        throwsFormatException,
      );
      pc.desk.peers[phone.id]!['stats'].remove('contactName');
      await expectLater(pc.rename(phone, '不支持'), throwsFormatException);
      await pc.desk.setActive(false);
      await pc.rename(phone, '已取消');
      await pc.desk.forget(phone.id);
      await expectLater(pc.rename(phone, 'unpaired'), throwsFormatException);
      await pc.restart();
      expect(pc.desk.trusted.containsKey(phone.id), isFalse);
      expect(phone.desk.name, 'Android');
    },
  );
}
