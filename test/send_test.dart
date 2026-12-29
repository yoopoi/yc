import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

class _Node {
  _Node(this.root);
  final Directory root;
  late final desk = Desk(_native, testing: true, port: 0);
  int selections = 0;

  File file(String name) => File(p.join(root.path, name));
  Future<dynamic> _native(String op, Json args) async {
    switch (op) {
      case 'info':
        return {
          'name': p.basename(root.path),
          'platform': 'Windows',
          'root': root.path,
        };
      case 'stats':
        return <String, dynamic>{};
      case 'interfaces':
        return <Json>[];
      case 'load':
      case 'save':
        return null;
      case 'pickRoot':
        selections++;
        return null;
      default:
        throw UnsupportedError(op);
    }
  }

  Future<void> pair(_Node other) async {
    desk.notice(other.desk.hello, '127.0.0.1');
    await desk.pair(other.desk.id, other.desk.issuePin());
    await other.desk.call('autoReceive', {'device': desk.id, 'enabled': false});
    await _until(() async {
      await Future.wait([desk.check(other.desk.id), other.desk.check(desk.id)]);
      return desk.peers[other.desk.id]?['online'] == true &&
          other.desk.peers[desk.id]?['online'] == true;
    });
  }

  Future<List<Json>> records(String field) async =>
      List<Json>.from((await desk.snapshot())[field]);
  Future<void> answer(String item, bool accept) async {
    final request = (await records(
      'offers',
    )).singleWhere((r) => r['path'] == item);
    await desk.call('answer', {'offer': request['offer'], 'accept': accept});
  }
}

Future<void> _until(FutureOr<bool> Function() condition) async {
  final clock = Stopwatch()..start();
  while (!await condition()) {
    if (clock.elapsed > const Duration(seconds: 10)) {
      fail('Timed out waiting for the peers');
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
}

void main() {
  late Directory sandbox;
  final nodes = <_Node>[];
  Future<_Node> create(String name, {bool web = false}) async {
    final node = _Node(Directory(p.join(sandbox.path, name)));
    nodes.add(node);
    await node.desk.start(
      web: web ? await Directory(p.join(sandbox.path, 'www')).create() : null,
    );
    return node;
  }

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('syncdesk-send-');
  });
  tearDown(() async {
    await Future.wait(nodes.map((node) => node.desk.stop()));
    nodes.clear();
    final root = await sandbox.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), root) &&
        p.basename(root).startsWith('syncdesk-send-')) {
      await sandbox.delete(recursive: true);
    }
  });

  test(
    'multi-recipient offers are independent and receipts are bound to the intended peer',
    () async {
      final sender = await create('sender'),
          b = await create('B'),
          c = await create('C');
      await sender.pair(b);
      await sender.pair(c);
      await sender.file('设计.txt').writeAsString('hello');
      await sender.file('photo.jpg').writeAsBytes([0, 1, 2]);
      await c.file('photo.jpg').writeAsString('already here');
      final items = await sender.desk.entries(sender.desk.id, '');
      final result = await sender.desk.call('sendMany', {
        'items': items,
        'devices': [b.desk.id, c.desk.id, b.desk.id, randomKey()],
      });
      expect(result['count'], 6);
      await _until(
        () async =>
            (await b.records('offers')).length == 2 &&
            (await c.records('offers')).length == 2,
      );
      var tasks = await sender.records('tasks');
      Json task(_Node receiver, String path) => tasks.singleWhere(
        (t) => t['to'] == receiver.desk.id && t['path'] == path,
      );
      expect(tasks, hasLength(6));
      expect(tasks.every((t) => t['outgoing'] == true), isTrue);
      expect(tasks.map((t) => t['key']).toSet(), hasLength(6));
      expect(tasks.where((t) => t['state'] == 'error'), hasLength(2));
      final pending = task(b, '设计.txt');
      expect(pending['state'], 'waiting');
      expect(await b.file('设计.txt').exists(), isFalse);
      await expectLater(sender.desk.call('root'), throwsFormatException);
      expect(sender.selections, 0);
      await expectLater(
        c.desk.remote(sender.desk.id, 'receipt', {
          'key': pending['key'],
          'from': b.desk.id,
          'state': 'complete',
          'done': 5,
          'total': 5,
        }),
        throwsFormatException,
      );
      expect(pending['state'], 'waiting');
      await sender.desk.call('clearTasks');
      expect(
        (await sender.records('tasks')).where((t) => t['state'] == 'waiting'),
        hasLength(4),
      );
      await Future.wait([
        b.answer('设计.txt', true),
        b.answer('photo.jpg', false),
        c.answer('设计.txt', false),
        c.answer('photo.jpg', true),
      ]);
      await _until(() async {
        tasks = await sender.records('tasks');
        return tasks.every((t) => t['state'] != 'waiting');
      });
      expect(pending['state'], 'waiting'); // Older snapshots are not mutated.
      expect(task(b, '设计.txt')['state'], 'complete');
      expect(task(b, '设计.txt')['done'], 5);
      expect(task(b, '设计.txt')['total'], 5);
      expect(task(b, 'photo.jpg')['state'], 'declined');
      expect(task(c, '设计.txt')['state'], 'declined');
      expect(task(c, 'photo.jpg')['state'], 'error');
      expect(await b.file('设计.txt').readAsString(), 'hello');
      expect(await b.file('photo.jpg').exists(), isFalse);
      expect(await c.file('photo.jpg').readAsString(), 'already here');
      await b.desk.remote(sender.desk.id, 'receipt', {
        'key': pending['key'],
        'state': 'declined',
        'done': 0,
        'total': 5,
      });
      tasks = await sender.records('tasks');
      expect(task(b, '设计.txt')['state'], 'complete');
      await sender.desk.call('root');
      expect(sender.selections, 1);
    },
  );

  test(
    'signed desktop RPC creates offers and retries an offline receipt',
    () async {
      final a = await create('pc', web: true), b = await create('phone');
      await a.pair(b);
      await a.file('大纲.txt').writeAsString('文字');
      final item = (await a.desk.entries(a.desk.id, '')).single;
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));
      final request = await client.postUrl(Uri.parse('${a.desk.origin}/rpc'));
      request.headers.set('x-session', a.desk.secret);
      request.headers.contentType = ContentType.json;
      request.add(
        utf8.encode(
          jsonEncode({
            'op': 'sendMany',
            'args': {
              'devices': [b.desk.id],
              'items': [
                {...item, 'device': a.desk.id},
              ],
            },
          }),
        ),
      );
      final response = await request.close();
      expect(response.statusCode, 200);
      expect(jsonDecode(await utf8.decodeStream(response))['count'], 1);
      await _until(() async => (await b.records('offers')).isNotEmpty);
      await a.desk.setActive(false);
      await b.desk.check(a.desk.id);
      await b.answer('大纲.txt', false);
      expect((await a.records('tasks')).single['state'], 'waiting');
      await a.desk.setActive(true);
      b.desk.notice(a.desk.hello, '127.0.0.1');
      await _until(() async {
        await b.desk.check(a.desk.id);
        await b.desk.snapshot();
        return (await a.records('tasks')).single['state'] == 'declined';
      });
    },
  );

  test(
    'folder receipts include total bytes and removed files invalidate parent downloads',
    () async {
      final a = await create('a'), b = await create('b');
      await a.pair(b);
      await a.desk.change(a.desk.id, 'mkdir', 'Data');
      await a.file('Data/one').writeAsString('1234');
      await a.file('Data/two').writeAsString('567');
      final folder = (await a.desk.entries(a.desk.id, '')).single;
      await a.desk.call('send', {...folder, 'device': b.desk.id});
      await b.answer('Data', true);
      await _until(
        () async => (await a.records('tasks')).single['state'] == 'complete',
      );
      expect((await a.records('tasks')).single['done'], 7);
      expect(b.desk.saved, hasLength(3));
      await b.file('Data/one').delete();
      final cache = (await b.desk.snapshot())['downloaded'] as Json;
      expect(cache.keys.single, endsWith('/Data/two'));
      await b.desk.call('change', {'path': 'Data/two', 'action': 'trash'});
      expect(b.desk.saved, isEmpty);
      await a.desk.call('transfer', {
        ...folder,
        'device': a.desk.id,
        'folder': 'dAtA',
      });
      final failed = (await a.records('tasks')).first;
      expect(failed['state'], 'error');
      expect(failed['error'], '无法复制到自身目录');
    },
  );
}
