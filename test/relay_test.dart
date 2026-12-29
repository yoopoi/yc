import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

Future<void> waitFor(Future<bool> Function() ready) async {
  final watch = Stopwatch()..start();
  while (!await ready()) {
    if (watch.elapsed > const Duration(seconds: 8)) {
      fail('Relay did not become ready');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

Future<void> connected(Desk a, Desk b) => waitFor(() async {
  await Future.wait([a.check(b.id), b.check(a.id)]);
  return a.peers[b.id]?['online'] == true && b.peers[a.id]?['online'] == true;
});

Future<void> pairDirect(Desk first, Desk second) async {
  first.notice(second.hello, '127.0.0.1');
  await first.pair(second.id, second.issuePin());
  await connected(first, second);
}

void main() {
  late Directory temp;
  late Desk a, b, c;
  final clips = <String, Json>{};
  final reads = <String>[];
  Desk node(String name) {
    String? config;
    return Desk(
      (op, args) async {
        switch (op) {
          case 'info':
            return {
              'platform': 'Android',
              'name': name,
              'root': p.join(temp.path, name),
            };
          case 'stats':
            return {'model': name};
          case 'clipboardRead':
            reads.add(name);
            return clips[name];
          case 'clipboardWrite':
            clips[name] = args;
            return null;
          case 'load':
            return config;
          case 'save':
            config = args['data'];
            return null;
          default:
            throw UnsupportedError(op);
        }
      },
      testing: true,
      port: 0,
    );
  }

  setUp(() async {
    clips.clear();
    reads.clear();
    temp = await Directory.systemTemp.createTemp('syncdesk-relay-');
    a = node('A');
    b = node('B');
    c = node('C');
    await Future.wait([a.start(), b.start(), c.start()]);
    await pairDirect(a, b);
    await pairDirect(b, c);
  });
  tearDown(() async {
    await Future.wait([a.stop(), b.stop(), c.stop()]);
    final root = await temp.resolveSymbolicLinks();
    final parent = await Directory.systemTemp.resolveSymbolicLinks();
    if (p.isWithin(parent, root) &&
        p.basename(root).startsWith('syncdesk-relay-')) {
      await temp.delete(recursive: true);
    }
  });

  Future<void> publish() async {
    await b.call('relay', {'enabled': true});
    await Future.wait([a.check(b.id), c.check(b.id)]);
    expect(a.peers[c.id]?['via'], b.id);
    expect(c.peers[a.id]?['via'], b.id);
  }

  Future<void> pairIndirect() async {
    await publish();
    await a.pair(c.id, c.issuePin());
    await connected(a, c);
    expect(a.peers[c.id]?['via'], b.id);
    expect(c.peers[a.id]?['via'], b.id);
  }

  test(
    'two phones pull through a relay without using the relay clipboard',
    () async {
      await pairIndirect();
      clips['C'] = {'kind': 'text', 'text': '手机 C'};
      await a.call('clipboardPull', {'device': c.id});
      expect(clips['A'], clips['C']);
      clips['A'] = {'kind': 'text', 'text': '手机 A'};
      await c.call('clipboardPull', {'device': a.id});
      expect(clips['C'], clips['A']);
      expect(clips.containsKey('B'), isFalse);
      expect(reads, ['C', 'A']);
    },
  );

  test(
    'B opts in and shares only the identity summary, A and C need a separate PIN',
    () async {
      expect(b.shareRoutes(a.id), isEmpty);
      await a.check(b.id);
      expect(a.peers, isNot(contains(c.id)));
      await publish();
      expect(b.shareRoutes(a.id).single, {
        'name': 'C',
        'id': c.id,
        'platform': 'Android',
      });
      expect(b.shareRoutes('unpaired'), isEmpty);
      await expectLater(a.entries(c.id, ''), throwsFormatException);
      await a.pair(c.id, c.issuePin());
      await connected(a, c);
      expect(a.trusted[c.id]['token'], c.trusted[a.id]['token']);
      expect(
        b.trusted.values.map((entry) => entry['token']),
        isNot(contains(a.trusted[c.id]['token'])),
      );
      expect(a.peers[c.id]!['stats']['model'], 'C');
      expect(c.peers[a.id]!['stats']['model'], 'A');
      await expectLater(
        a.change(c.id, 'mkdir', 'only-C-can-allow'),
        throwsFormatException,
      );
      await c.call('grant', {'device': a.id, 'write': true});
      await a.change(c.id, 'mkdir', 'OK');
      expect((await a.entries(c.id, '')).single['name'], 'OK');
      expect(await b.entries(b.id, ''), isEmpty);
    },
  );

  test(
    'one hop carries files, byte ranges and reverse transfer offers',
    () async {
      await pairIndirect();
      final bytes = List.generate(1024 * 1024 + 123, (i) => i % 251);
      await File(p.join(c.share.root.path, 'flow.bin')).writeAsBytes(bytes);
      final source = (await a.entries(c.id, '')).single;
      final range = await a.request(
        c.id,
        'file',
        path: 'flow.bin',
        range: 'bytes=100-119',
      );
      expect(range.statusCode, 206);
      expect(await range.expand((b) => b).toList(), bytes.sublist(100, 120));
      await a.call('transfer', {...source, 'device': c.id});
      await waitFor(
        () async => (await a.snapshot())['tasks'].first['state'] != 'running',
      );
      final task = (await a.snapshot())['tasks'].first as Json;
      expect(task['state'], 'complete', reason: task['error']);
      expect(
        await File(p.join(a.share.root.path, 'flow.bin')).readAsBytes(),
        bytes,
      );
      expect(await b.entries(b.id, ''), isEmpty);
      await File(p.join(a.share.root.path, '答复.txt')).writeAsString('已收到');
      final response = (await a.entries(
        a.id,
        '',
      )).firstWhere((e) => e['name'] == '答复.txt');
      await c.call('autoReceive', {'device': a.id, 'enabled': false});
      await a.call('send', {...response, 'device': c.id});
      final offer = (await c.snapshot())['offers'].single;
      await c.call('answer', {'offer': offer['offer'], 'accept': true});
      await waitFor(
        () async => (await c.snapshot())['tasks'].first['state'] != 'running',
      );
      expect(
        await File(p.join(c.share.root.path, '答复.txt')).readAsString(),
        '已收到',
      );
      expect(await b.entries(b.id, ''), isEmpty);
    },
  );

  test(
    'no multi-hop routing, opt-out revokes channels and direct discovery wins',
    () async {
      await pairIndirect();
      await a.setRelay(true);
      await c.setRelay(true);
      expect(a.shareRoutes(b.id), isEmpty);
      expect(c.shareRoutes(b.id), isEmpty);
      await b.setRelay(false);
      await a.check(b.id);
      await expectLater(a.entries(c.id, ''), throwsFormatException);
      await b.setRelay(true);
      await a.check(b.id);
      await c.check(b.id);
      await connected(a, c);
      a.notice(c.hello, '127.0.0.1');
      c.notice(a.hello, '127.0.0.1');
      await connected(a, c);
      expect(a.peers[c.id]?['via'], isNull);
      expect(c.peers[a.id]?['via'], isNull);
      await b.setActive(false);
      expect(await a.entries(c.id, ''), isEmpty);
    },
  );

  test('B removing C immediately withdraws C from advertised routes', () async {
    await pairIndirect();
    await b.forget(c.id);
    expect(b.shareRoutes(a.id), isEmpty);
    await a.check(b.id);
    expect(a.peers[c.id]?['online'], isFalse);
    await expectLater(a.entries(c.id, ''), throwsFormatException);
    expect(a.trusted.containsKey(c.id), isTrue);
  });

  test(
    'a pinned adapter authenticates both hops and fails closed when missing',
    () async {
      // Drop old HttpClients so the new connections must use sourceAddress.
      await b.forget(a.id);
      await b.forget(c.id);
      b.binding = '127.0.0.1';
      b.networks = [
        {'ip': '127.0.0.1', 'mask': '255.255.255.0'},
      ];
      b.settings['adapter'] = 'local';
      await pairDirect(b, a);
      await pairDirect(b, c);
      await pairIndirect();
      expect(await a.entries(c.id, ''), isEmpty);
      b.networks = [];
      expect(b.shareRoutes(a.id), isEmpty);
      await expectLater(b.entries(c.id, ''), throwsFormatException);
    },
  );
}
