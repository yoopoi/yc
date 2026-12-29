import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/storage.dart';

import 'drop_fixture.dart';

void main() {
  late Directory sandbox, explorer;
  final nodes = <DropNode>[];
  late DropNode pc;
  Future<DropNode> create(String name, {String platform = 'Android'}) async {
    final n = DropNode(Directory(p.join(sandbox.path, name)), platform);
    nodes.add(n);
    await n.start();
    return n;
  }

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('syncdesk-drag-');
    explorer = await Directory(p.join(sandbox.path, 'unshared')).create();
    pc = await create('pc', platform: 'Windows');
  });
  tearDown(() async {
    await Future.wait(nodes.map((n) => n.desk.stop()));
    nodes.clear();
    final resolved = await sandbox.resolveSymbolicLinks();
    if (p.isWithin(
          await Directory.systemTemp.resolveSymbolicLinks(),
          resolved,
        ) &&
        p.basename(resolved).startsWith('syncdesk-drag-')) {
      await sandbox.delete(recursive: true);
    }
  });

  test(
    'history never truncates a completed batch at the 100 item boundary',
    () async {
      await pc.desk.stop();
      final batch = randomKey();
      final settings = jsonDecode(pc.saved!) as Json;
      settings['transfers'] = [
        for (var i = 0; i < 150; i++)
          {
            'key': randomKey(),
            'batch': batch,
            'state': 'complete',
            'name': '$i.txt',
          },
      ];
      pc.saved = jsonEncode(settings);
      await pc.start();
      final file = await File(
        p.join(explorer.path, 'next.txt'),
      ).writeAsString('data');
      await pc.complete(await pc.external([file.path], pc, ''));
      expect(
        (await pc.tasks()).where((t) => t['batch'] == batch),
        hasLength(150),
      );
    },
  );

  test('a resumed upload cannot cross a remote shared root change', () async {
    final phone = await create('phone');
    await pc.pair(phone);
    await phone.grant(pc);
    final status = await pc.desk.remote(phone.id, 'status');
    final scope = status['shareId'];
    expect(scope, isNotNull);
    expect(jsonEncode(status), isNot(contains(phone.root.path)));
    await phone.desk.call('change', {'action': 'mkdir', 'path': 'Inbox'});
    final updated = await pc.desk.remote(phone.id, 'status');
    expect(updated['shareRevision'], greaterThan(status['shareRevision']));
    expect(updated['shareId'], scope);
    final file = await File(
      p.join(explorer.path, 'check.txt'),
    ).writeAsString('data');
    final gate = pc.desk.gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final batch = await pc.external([file.path], phone, 'Inbox');
    await awaitDrop(() async => pc.desk.activeUploads == 1);
    final replacement = phone.nextRoot = await Directory(
      p.join(sandbox.path, 'new'),
    ).create();
    await Directory(p.join(replacement.path, 'Inbox')).create();
    await phone.desk.call('root');
    final changed = await pc.desk.remote(phone.id, 'status');
    expect(changed['shareId'], isNot(scope));
    gate.complete();
    await pc.complete(batch, state: 'error');
    expect((await pc.tasks()).first['error'], contains('共享目录已更换'));
    expect(
      await File(p.join(replacement.path, 'Inbox', 'check.txt')).exists(),
      isFalse,
    );
    for (final (op, args) in <(String, Json)>[
      ('list', {'path': 'Inbox'}),
      ('change', {'path': 'Inbox', 'action': 'trash'}),
      ('resume', {'path': 'Inbox/new', 'action': 'mkdir', 'key': randomKey()}),
    ]) {
      await expectLater(
        pc.desk.remote(phone.id, op, {...args, 'shareId': scope}),
        throwsFormatException,
      );
    }
    expect(
      await Directory(p.join(replacement.path, 'Inbox')).list().isEmpty,
      isTrue,
    );
    await phone.desk.stop();
    await phone.start();
    expect((await phone.desk.snapshot())['shareId'], changed['shareId']);
  });

  test(
    'folder copy rejects filtered children before publishing an incomplete folder',
    () async {
      final phone = await create('phone');
      await pc.pair(phone);
      await phone.dir('source').create();
      await phone.file('source/ok.txt').writeAsString('ok');
      await phone
          .file('source/.syncdesk-private')
          .writeAsString('ignored in browser');
      expect(await pc.desk.entries(phone.id, 'source'), hasLength(1));
      final batch = await pc.internal(phone, 'source', pc, '');
      await pc.complete(batch, state: 'error');
      expect(await pc.dir('source').exists(), isFalse);
    },
  );

  test(
    'Explorer selection recursively copies only selected paths, including empty folders; token is one use',
    () async {
      final tree = Directory(p.join(explorer.path, '资料'));
      await Directory(p.join(tree.path, 'empty')).create(recursive: true);
      await File(p.join(tree.path, 'sample.txt')).writeAsString('中文内容');
      await File(
        p.join(explorer.path, 'private.txt'),
      ).writeAsString('unrelated');
      final singles = <String>[];
      for (int i = 0; i < 8; i++) {
        final file = await File(
          p.join(explorer.path, '$i.md'),
        ).writeAsString('Test $i');
        singles.add(file.path);
      }
      await pc.dir('drop').create();
      final result = await pc.external([...singles, tree.path], pc, 'drop');
      expect(result['count'], 9);
      expect(jsonEncode(await pc.tasks()), isNot(contains('unshared')));
      await expectLater(
        pc.desk.call('dropTransfer', {'to': pc.id, 'token': dropToken}),
        throwsFormatException,
      );
      await pc.complete(result);
      expect(await pc.file('drop/资料/sample.txt').readAsString(), '中文内容');
      expect(await pc.dir('drop/资料/empty').exists(), isTrue);
      expect(await pc.file('drop/private.txt').exists(), isFalse);
      for (int i = 0; i < 8; i++) {
        expect(await pc.file('drop/$i.md').readAsString(), 'Test $i');
        expect(await File(singles[i]).exists(), isTrue);
      }
      expect(pc.desk.settings['dropOrigins'], isEmpty);
      expect(await pc.tasks(), everyElement(containsPair('external', true)));
      await expectLater(
        DropSource(tree.path).resolve('private.txt'),
        throwsFormatException,
      );
    },
  );

  test(
    'blocked sources, traversal, existing names and recursive destinations fail without overwrites',
    () async {
      await pc.dir('source/nested').create(recursive: true);
      final source = await pc.file('source/test.txt').writeAsString('from');
      await pc.file('test.txt').writeAsString('existing');
      await expectLater(
        pc.internal(pc, 'source', pc, 'source/nested'),
        throwsFormatException,
      );
      await expectLater(
        pc.external([pc.dir('source').path], pc, 'source/nested'),
        throwsFormatException,
      );
      await expectLater(
        pc.internal(pc, 'source/test.txt', pc, 'source'),
        throwsFormatException,
      );
      await expectLater(
        pc.internal(pc, 'source/test.txt', pc, ''),
        throwsFormatException,
      );
      await expectLater(
        pc.external([source.path], pc, '..'),
        throwsFormatException,
      );
      await expectLater(
        pc.external([source.path, source.path], pc, 'source/nested'),
        throwsFormatException,
      );
      await expectLater(
        pc.external(['../test.txt'], pc, ''),
        throwsFormatException,
      );
      await expectLater(
        pc.desk.call('dropTransfer', {
          'to': pc.id,
          'items': [
            {
              'device': pc.id,
              'path': source.path,
              'size': 4,
              'time': 0,
              'dir': false,
            },
          ],
        }),
        throwsFormatException,
      );
      expect(await pc.tasks(), isEmpty);
      expect(await pc.file('test.txt').readAsString(), 'existing');
      await pc.complete(
        await pc.internal(pc, 'source/test.txt', pc, 'source/nested'),
      );
      expect(await pc.file('source/nested/test.txt').readAsString(), 'from');
      expect(await source.readAsString(), 'from');
    },
  );

  test(
    'a link inside a dropped directory cannot expose files outside the selected tree',
    () async {
      final tree = await Directory(p.join(explorer.path, 'selected')).create();
      final secret = await Directory(p.join(explorer.path, 'private')).create();
      await File(p.join(secret.path, 'secret.txt')).writeAsString('private');
      final link = await Link(
        p.join(tree.path, 'redirect'),
      ).create(secret.path);
      try {
        await expectLater(
          pc.external([p.join(link.path, 'secret.txt')], pc, ''),
          throwsFormatException,
        );
        await expectLater(
          pc.external([link.path], pc, ''),
          throwsFormatException,
        );
        await pc.complete(
          await pc.external([tree.path], pc, ''),
          state: 'error',
        );
        expect(await pc.dir('selected').exists(), isFalse);
        expect(pc.desk.settings['dropOrigins'], isEmpty);
      } finally {
        await link.delete();
      }
    },
  );

  test(
    'paired tabs support local, cross peer, same phone and reverse copies with remote write permission',
    () async {
      final a = await create('phoneA'), b = await create('phoneB');
      await pc.pair(a);
      await pc.pair(b);
      await pc.file('design.md').writeAsString('notes');
      await a.dir('A').create();
      await a.dir('B').create();
      await expectLater(
        pc.internal(pc, 'design.md', a, 'A'),
        throwsFormatException,
      );
      await a.grant(pc);
      await b.grant(pc);
      await pc.complete(await pc.internal(pc, 'design.md', a, 'A'));
      await pc.complete(await pc.internal(a, 'A/design.md', a, 'B'));
      await pc.complete(await pc.internal(a, 'B', b, ''));
      await pc.complete(await pc.internal(b, 'B', pc, ''));
      for (final peer in [pc, a, b]) {
        expect(await peer.file('B/design.md').readAsString(), 'notes');
      }
      expect(await a.file('A/design.md').readAsString(), 'notes');
      await expectLater(pc.internal(a, 'A', a, 'A'), throwsFormatException);
      await expectLater(
        pc.internal(a, 'A/design.md', a, 'B'),
        throwsFormatException,
      );
    },
  );

  test(
    'shareRevision changes on visible remote mutations, never reads, retries or denied writes',
    () async {
      final phone = await create('mobile');
      await pc.pair(phone);
      Future<int> revision() async =>
          (await phone.desk.snapshot())['shareRevision'] as int;
      final initial = await revision();
      final key = randomKey();
      Future<Json> mkdir() => pc.desk.remote(phone.id, 'resume', {
        'action': 'mkdir',
        'path': 'inbox',
        'key': key,
      });
      await expectLater(mkdir(), throwsFormatException);
      await pc.desk.entries(phone.id, '');
      expect(await revision(), initial);
      await phone.grant(pc);
      await mkdir();
      expect(await revision(), initial + 1);
      await mkdir();
      await pc.desk.remote(phone.id, 'resume', {
        'key': key,
        'action': 'release',
      });
      expect(await revision(), initial + 1);
      final sample = await File(
        p.join(explorer.path, 'file.txt'),
      ).writeAsString('test');
      await pc.complete(await pc.external([sample.path], phone, 'inbox'));
      expect(await revision(), initial + 2);
      await pc.desk.change(phone.id, 'rename', 'inbox/file.txt', 'new.txt');
      expect(await revision(), initial + 3);
      await pc.desk.change(phone.id, 'trash', 'inbox/new.txt');
      expect(await revision(), initial + 4);
      expect((await pc.desk.snapshot())['shareRevision'], 0);
    },
  );

  test(
    'a batch is bounded to three concurrent uploads before and after restart',
    () async {
      final phone = await create('mobile');
      await pc.pair(phone);
      await phone.grant(pc);
      final files = <String>[];
      for (var i = 0; i < 9; i++) {
        files.add(
          (await File(
            p.join(explorer.path, '$i.txt'),
          ).writeAsString('$i')).path,
        );
      }
      Future<Set<String>> checkQueue() async {
        await awaitDrop(() async => pc.desk.activeUploads >= 3);
        final tasks = await pc.tasks();
        expect(tasks, hasLength(9));
        expect(tasks.where((t) => t['state'] == 'running'), hasLength(3));
        expect(tasks.where((t) => t['state'] == 'waiting'), hasLength(6));
        final ids = tasks.map((t) => t['key'] as String).toSet();
        expect(ids, hasLength(9));
        return ids;
      }

      pc.desk.gate = Completer<void>();
      late Json result;
      late Set<String> initial;
      try {
        result = await pc.external(files, phone, '');
        initial = await checkQueue();
        await pc.desk.setActive(false);
      } finally {
        pc.desk.gate!.complete();
      }
      await pc.desk.stop();
      await pc.start();
      pc.desk.gate = Completer<void>();
      try {
        pc.desk.notice(phone.desk.hello, '127.0.0.1');
        await pc.desk.check(phone.id);
        expect(await checkQueue(), initial);
      } finally {
        pc.desk.gate!.complete();
      }
      await pc.complete(result);
      expect(await phone.desk.entries(phone.id, ''), hasLength(9));
      expect(pc.desk.settings['dropOrigins'], isEmpty);
    },
  );

  test(
    'external task reconnects after restart without adding the source to the share or requesting a second token',
    () async {
      final phone = await create('mobile');
      await pc.pair(phone);
      await phone.grant(pc);
      final path = await File(
        p.join(explorer.path, 'report.md'),
      ).writeAsString('private upload source');
      pc.desk.disconnectUploads = true;
      final result = await pc.external([path.path], phone, '');
      await awaitDrop(
        () async => (await pc.tasks()).single['state'] == 'reconnecting',
      );
      expect(await pc.file('report.md').exists(), isFalse);
      expect(jsonEncode(await pc.tasks()), isNot(contains('unshared')));
      expect(pc.tokens, isEmpty);
      await pc.desk.stop();
      await pc.start();
      pc.desk.notice(phone.desk.hello, '127.0.0.1');
      await pc.desk.check(phone.id);
      await pc.complete(result);
      expect(
        await phone.file('report.md').readAsString(),
        'private upload source',
      );
      expect(await pc.file('report.md').exists(), isFalse);
      expect(pc.desk.settings['dropOrigins'], isEmpty);
    },
  );
}
