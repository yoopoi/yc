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

  Future<Json> source(DropNode from, String path) async {
    final parent = path.contains('/')
        ? path.substring(0, path.lastIndexOf('/'))
        : '';
    final item = (await pc.desk.entries(
      from.id,
      parent,
    )).singleWhere((e) => e['path'] == path);
    return {'device': from.id, ...item};
  }

  Future<Json> drop(List<Json> items, DropNode to, [String folder = '']) =>
      pc.desk.call('dropTransfer', {
        'ask': true,
        'to': to.id,
        'folder': folder,
        'items': items,
      });
  Future<Json> resolve(Json pending, Map<String, String> choices) => pc.desk
      .call('resolveDrop', {'pending': pending['pending'], 'choices': choices});
  Future<List<String>> backups(DropNode who) => who
      .dir('.syncdesk-trash')
      .list(recursive: true, followLinks: false)
      .where((e) => e is File)
      .asyncMap((e) => (e as File).readAsString())
      .toList();

  test(
    'answering an invitation preserves pending and declined receipts across conflicts',
    () async {
      final phone = await create('Android');
      await pc.pair(phone);
      await phone.desk.call('autoReceive', {'device': pc.id, 'enabled': false});
      await pc.file('incoming.md').writeAsString('from sender');
      await phone.file('incoming.md').writeAsString('original');
      Future<List> offers() async => (await phone.desk.snapshot())['offers'];
      Future<Json> prompt() async => phone.desk.call('answer', {
        'ask': true,
        'accept': true,
        'offer': (await offers()).single['offer'],
      });
      for (final action in ['skip', 'keep', 'replace']) {
        await pc.desk.call('send', {
          ...await source(pc, 'incoming.md'),
          'device': phone.id,
        });
        final first = await prompt();
        await phone.desk.call('resolveDrop', {
          'pending': first['pending'],
          'cancel': true,
        });
        expect(await offers(), hasLength(1));
        final pending = await prompt();
        expect(pending['conflicts'][0]['canReplace'], isTrue);
        final result = await phone.desk.call('resolveDrop', {
          'pending': pending['pending'],
          'choices': {'0': action},
        });
        expect(await offers(), isEmpty);
        if (action != 'skip') await phone.complete(result);
        await awaitDrop(
          () async =>
              (await pc.tasks()).first['state'] ==
              (action == 'skip' ? 'declined' : 'complete'),
        );
        expect(
          await phone.file('incoming.md').readAsString(),
          action == 'replace' ? 'from sender' : 'original',
        );
      }
      expect(await phone.file('incoming (2).md').readAsString(), 'from sender');
      expect(await backups(phone), ['original']);
    },
  );

  test(
    'withdrawal or expiration while resolving an offer prevents replacement',
    () async {
      final sender = await create('phone');
      await pc.pair(sender);
      await pc.desk.call('autoReceive', {
        'device': sender.id,
        'enabled': false,
      });
      await pc.file('same.txt').writeAsString('protected');
      await sender.file('same.txt').writeAsString('incoming');
      final item = (await sender.desk.entries(sender.id, '')).single;
      for (final withdraw in [true, false]) {
        await sender.desk.call('send', {...item, 'device': pc.id});
        final offer = (await pc.desk.snapshot())['offers'].single;
        final plan = await pc.desk.call('answer', {
          'offer': offer['offer'],
          'ask': true,
          'accept': true,
        });
        if (withdraw) {
          await sender.desk.call('cancel', {
            'key': (await sender.tasks()).first['key'],
          });
          await awaitDrop(
            () async => (await pc.desk.snapshot())['offers'].isEmpty,
          );
        } else {
          pc.desk.settings['offers'].single['at'] = 0;
        }
        await expectLater(
          resolve(plan, {'0': 'replace'}),
          throwsFormatException,
        );
        expect(await pc.tasks(), isEmpty);
        expect(await pc.file('same.txt').readAsString(), 'protected');
      }
    },
  );

  test(
    'Windows keep both handles case-only collisions and occupied suffixes',
    () async {
      await pc.dir('sub').create();
      await pc.file('sub/file.txt').writeAsString('v2');
      await pc.file('FILE.TXT').writeAsString('v1');
      await pc.file('FILE (2).TXT').writeAsString('occupied');
      final plan = await drop([await source(pc, 'sub/file.txt')], pc);
      expect(plan['conflicts'][0]['suggestion'], 'file (3).txt');
      await pc.complete(await resolve(plan, {'0': 'keep'}));
      expect(await pc.file('FILE.TXT').readAsString(), 'v1');
      expect(await pc.file('file (3).txt').readAsString(), 'v2');
    },
  );

  test(
    'a released upload cannot recreate staging after a delayed request',
    () async {
      final phone = await create('Android');
      await pc.pair(phone);
      await phone.grant(pc);
      final key = randomKey();
      await pc.desk.remote(phone.id, 'resume', {
        'action': 'release',
        'key': key,
      });
      await expectLater(
        pc.desk.remote(phone.id, 'resume', {
          'action': 'stageDirectory',
          'key': key,
          'path': 'late',
        }),
        throwsFormatException,
      );
      expect(await phone.dir('.syncdesk-resume').exists(), isFalse);
    },
  );

  test(
    'one Explorer token waits for all decisions; no native paths in the prompt or history',
    () async {
      final paths = <String>[];
      for (final name in ['fresh', 'change', 'keep.txt', 'skip']) {
        final file = await File(
          p.join(explorer.path, name),
        ).writeAsString('new $name');
        paths.add(file.path);
        if (name != 'fresh') await pc.file(name).writeAsString('old $name');
      }
      await pc.file('keep (2).txt').writeAsString('occupied');
      pc.tokens[dropToken] = paths;
      final plan = await pc.desk.call('dropTransfer', {
        'to': pc.id,
        'token': dropToken,
        'ask': true,
      });
      expect(plan['count'], 4);
      expect((plan['conflicts'] as List).map((c) => c['index']), [1, 2, 3]);
      expect(plan['conflicts'][1]['suggestion'], 'keep (3).txt');
      expect(jsonEncode(plan), isNot(contains('unshared')));
      expect(await pc.tasks(), isEmpty);
      expect(await pc.file('fresh').exists(), isFalse);
      final batch = await resolve(plan, {
        '1': 'replace',
        '2': 'keep',
        '3': 'skip',
      });
      expect(batch['skipped'], 1);
      expect(batch['count'], 3);
      await pc.complete(batch);
      expect(await pc.file('fresh').readAsString(), 'new fresh');
      expect(await pc.file('change').readAsString(), 'new change');
      expect(await backups(pc), ['old change']);
      expect(await pc.file('keep.txt').readAsString(), 'old keep.txt');
      expect(await pc.file('keep (3).txt').readAsString(), 'new keep.txt');
      expect(await pc.file('keep (2).txt').readAsString(), 'occupied');
      expect(await pc.file('skip').readAsString(), 'old skip');
      expect(jsonEncode(await pc.tasks()), isNot(contains('unshared')));
      await expectLater(resolve(plan, {}), throwsFormatException);
    },
  );

  test(
    'self and ancestor replacement are refused, keep both generates unique names',
    () async {
      await pc.dir('docs/docs').create(recursive: true);
      await pc.file('docs/docs/test.md').writeAsString('important');
      for (final path in ['docs', 'docs/docs']) {
        final same = await drop([await source(pc, path)], pc);
        expect(same['conflicts'][0]['canReplace'], isFalse);
        same['conflicts'][0]['canReplace'] = true;
        await expectLater(
          resolve(same, {'0': 'replace'}),
          throwsFormatException,
        );
      }
      final item = await source(pc, 'docs');
      final plan = await drop([item, item], pc);
      expect(plan['conflicts'][0]['suggestion'], 'docs (2)');
      expect(plan['conflicts'][1]['suggestion'], 'docs (3)');
      await pc.complete(await resolve(plan, {'0': 'keep', '1': 'keep'}));
      for (final name in ['docs', 'docs (2)', 'docs (3)']) {
        expect(await pc.file('$name/docs/test.md').readAsString(), 'important');
      }
      await expectLater(drop([item], pc, 'docs/docs'), throwsFormatException);
    },
  );

  test(
    'cancel, skip, incomplete decisions and stale targets never destroy the original',
    () async {
      await pc.dir('source').create();
      await pc.file('source/a').writeAsString('new');
      final old = await pc.file('a').writeAsString('old');
      final item = await source(pc, 'source/a');
      final abort = await drop([item], pc);
      await pc.desk.call('resolveDrop', {
        'pending': abort['pending'],
        'cancel': true,
      });
      await expectLater(
        resolve(abort, {'0': 'replace'}),
        throwsFormatException,
      );
      await expectLater(
        resolve(await drop([item], pc), {}),
        throwsFormatException,
      );
      final skipped = await resolve(await drop([item], pc), {'0': 'skip'});
      expect(skipped['count'], 0);
      expect(skipped['skipped'], 1);
      expect(await pc.tasks(), isEmpty);
      final prompt = await drop([item], pc);
      await old.writeAsString('unexpected edit');
      await pc.complete(
        await resolve(prompt, {'0': 'replace'}),
        state: 'error',
      );
      expect(await old.readAsString(), 'unexpected edit');
      expect(await pc.file('source/a').readAsString(), 'new');
    },
  );

  test(
    'remote directory replacement is staged, durable across lost ack, and backed up just once',
    () async {
      final phone = await create('Android');
      await pc.pair(phone);
      await phone.grant(pc);
      await pc.dir('project/images/empty').create(recursive: true);
      await pc.file('project/images/art.txt').writeAsString('version 2');
      await phone.dir('target/project').create(recursive: true);
      await phone.file('target/project/notes').writeAsString('version 1');
      final plan = await drop([await source(pc, 'project')], phone, 'target');
      expect(plan['conflicts'][0]['canReplace'], isTrue);
      final gate = pc.desk.gate = Completer<void>();
      pc.desk.loseCommitResponse = true;
      final batch = await resolve(plan, {'0': 'replace'});
      try {
        await awaitDrop(() async => pc.desk.activeUploads == 1);
        expect(
          await phone.file('target/project/notes').readAsString(),
          'version 1',
        );
        expect(await phone.dir('target/project/images').exists(), isFalse);
        expect((await pc.desk.entries(phone.id, 'target')), hasLength(1));
      } finally {
        gate.complete();
      }
      await pc.complete(batch);
      expect(pc.desk.loseCommitResponse, isFalse);
      expect(
        await phone.file('target/project/images/art.txt').readAsString(),
        'version 2',
      );
      expect(await phone.dir('target/project/images/empty').exists(), isTrue);
      expect(await phone.file('target/project/notes').exists(), isFalse);
      expect(await backups(phone), ['version 1']);
      expect((await pc.tasks()).single['done'], 9);
    },
  );

  test(
    'cancel an in-flight replacement without exposing an incomplete folder',
    () async {
      final phone = await create('Android');
      await pc.pair(phone);
      await phone.grant(pc);
      await pc.dir('project').create();
      await pc.file('project/art.txt').writeAsString('version 2');
      await phone.file('project').writeAsString('original file');
      final gate = pc.desk.gate = Completer<void>();
      final plan = await drop([await source(pc, 'project')], phone);
      final batch = await resolve(plan, {'0': 'replace'});
      try {
        await awaitDrop(() async => pc.desk.activeUploads == 1);
        final next = await drop([await source(pc, 'project')], phone);
        expect(next['conflicts'][0]['canReplace'], isFalse);
        await pc.desk.call('cancel', {'key': (await pc.tasks()).single['key']});
      } finally {
        gate.complete();
      }
      await pc.complete(batch, state: 'cancelled');
      expect(await phone.file('project').readAsString(), 'original file');
      expect(await phone.dir('.syncdesk-trash').exists(), isFalse);
    },
  );

  test(
    'clipboard download records actual keep-both and replaced file paths',
    () async {
      final phone = await create('Android');
      await pc.pair(phone);
      await pc.dir('archive').create();
      await pc.file('archive/notes.md').writeAsString('old');
      await phone.file('notes.md').writeAsString('from android');
      final item = await source(phone, 'notes.md');
      for (final choice in ['keep', 'replace']) {
        final prompt = await pc.desk.call('transfer', {
          ...item,
          'folder': 'archive',
          'ask': true,
        });
        await pc.complete(await resolve(prompt, {'0': choice}));
        final local = pc.desk.saved['${phone.id}/notes.md']['path'];
        expect(
          local,
          choice == 'keep' ? 'archive/notes (2).md' : 'archive/notes.md',
        );
        expect(await pc.file(local).readAsString(), 'from android');
      }
      expect(await backups(pc), ['old']);
    },
  );

  test(
    'checked cut and paste makes a single rename on local and remote devices',
    () async {
      final phone = await create('Android');
      await pc.pair(phone);
      await phone.grant(pc);
      for (final node in [pc, phone]) {
        await node.dir('archive').create();
        await node.file('archive/index.md').writeAsString('old');
        for (final choice in ['skip', 'keep', 'replace']) {
          await node.file('index.md').writeAsString('new');
          final prompt = await pc.desk.call('change', {
            ...await source(node, 'index.md'),
            'action': 'move',
            'newName': 'archive',
            'ask': true,
          });
          final result = await resolve(prompt, {'0': choice});
          expect(result['count'], choice == 'skip' ? 0 : 1);
          expect(await node.file('index.md').exists(), choice == 'skip');
          expect(
            await node.file('archive/index.md').readAsString(),
            choice == 'replace' ? 'new' : 'old',
          );
        }
        expect(await node.file('archive/index (2).md').readAsString(), 'new');
        expect(await backups(node), ['old']);
      }
    },
  );
}
