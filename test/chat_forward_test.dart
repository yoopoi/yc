import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/storage.dart';

import 'drop_fixture.dart';

class _Node extends DropNode {
  _Node(Directory sandbox, String name, String platform)
    : chat = Directory(p.join(sandbox.path, name, 'chat')),
      super(Directory(p.join(sandbox.path, name, 'shared')), platform);

  final Directory chat;
  final revealed = <String>[];
  bool rejectCommit = false;

  @override
  Future<dynamic> native(String op, Json args) async {
    if (op == 'info') {
      return {...await super.native(op, args) as Json, 'chatRoot': chat.path};
    }
    if (op == 'revealChatFile') {
      revealed.add(args['path']);
      return null;
    }
    if (op == 'save' &&
        rejectCommit &&
        args['data'].contains('"pendingChatImport"')) {
      throw const FileSystemException('模拟入队失败');
    }
    return super.native(op, args);
  }

  Future<List<Json>> messages(_Node peer) async {
    final result = await desk.call('chatList', {'device': peer.id});
    return List<Json>.from(result['messages']);
  }

  Future<Json> forward(_Node peer, Json row, List<String> targets) =>
      desk.call('chatForward', {
        'device': peer.id,
        'id': row['id'],
        'devices': targets,
        // The engine must only use the original conversation's database row.
        'path': p.join(chat.path, 'messages.sqlite'),
        'localAttachment': randomKey(),
        'name': 'messages.sqlite',
        'text': '伪造消息',
      });

  Future<Json> forwardMany(
    _Node peer,
    List<String> ids,
    List<String> targets,
  ) => desk.call('chatForward', {
    'device': peer.id,
    'ids': ids,
    'devices': targets,
    'path': p.join(chat.path, 'messages.sqlite'),
    'text': '伪造消息',
  });

  Future<String> note(String text) async =>
      (await desk.call('chatSend', {'device': id, 'text': text}))['id'];

  Future<Json> reveal(_Node peer, Json row) => desk.call('chatReveal', {
    'device': peer.id,
    'id': row['id'],
    'path': p.join(chat.path, 'messages.sqlite'),
  });

  File attachment(Json row) => File(
    p.join(
      chat.path,
      'Files',
      row['localAttachment'] == null ? row['peer'] : id,
      row['localAttachment'] ?? row['id'],
      row['name'],
    ),
  );

  Future<void> sendFile(_Node peer, String contents) async {
    await file('中文附件.txt').writeAsString(contents);
    await desk.call('chatSend', {
      'device': peer.id,
      'items': await desk.entries(id, ''),
    });
    await file('中文附件.txt').delete();
  }

  Future<void> reconnect(_Node peer) async {
    desk.notice(peer.desk.hello, '127.0.0.1');
    peer.desk.notice(desk.hello, '127.0.0.1');
    await awaitDrop(() async {
      await Future.wait([desk.check(peer.id), peer.desk.check(id)]);
      return desk.peers[peer.id]?['online'] == true &&
          peer.desk.peers[id]?['online'] == true;
    });
  }
}

void main() {
  late Directory sandbox;
  late _Node pc, phone, tablet;
  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('syncdesk-forward-');
    pc = _Node(sandbox, 'pc', 'Windows');
    phone = _Node(sandbox, 'phone', 'Android');
    tablet = _Node(sandbox, 'tablet', 'Android');
    await Future.wait([pc.start(), phone.start(), tablet.start()]);
    await pc.pair(phone);
    await pc.pair(tablet);
  });

  tearDown(() async {
    await Future.wait([pc.desk.stop(), phone.desk.stop(), tablet.desk.stop()]);
    final resolved = await sandbox.resolveSymbolicLinks();
    if (p.isWithin(
          await Directory.systemTemp.resolveSymbolicLinks(),
          resolved,
        ) &&
        p.basename(resolved).startsWith('syncdesk-forward-')) {
      await sandbox.delete(recursive: true);
    }
  });

  test(
    'mixed forwards keep source order for local, online and restarted offline chats',
    () async {
      await pc.note('第一条');
      await pc.sendFile(pc, '第二条');
      await pc.note('第三条');
      await pc.sendFile(pc, '第四条');
      final source = await pc.messages(pc);
      final ids = [for (final row in source) row['id'] as String];
      await tablet.desk.setActive(false);
      await pc.desk.check(tablet.id);
      final result = await pc.forwardMany(
        pc,
        [...ids.reversed, ids.first],
        [pc.id, phone.id, tablet.id, tablet.id],
      );
      expect(result['count'], 12);
      expect(result['saved'], 4);
      expect(result['failed'], 0);
      final details = List<Json>.from(result['results']);
      expect(details, hasLength(12));
      expect(details.every((r) => r['ok'] == true), isTrue);
      expect(
        details.where((r) => r['device'] == tablet.id).map((r) => r['id']),
        ids,
      );
      expect(details.map((r) => r['batch']).nonNulls.toSet(), hasLength(2));
      final local = (await pc.messages(pc)).skip(4).toList();
      final pending = await pc.messages(tablet);
      final online = await pc.messages(phone);
      final copies = [...source, ...local, ...pending, ...online];
      expect(copies.map((row) => row['id']).toSet(), hasLength(16));
      expect(pending.map((row) => row['kind']), [
        'text',
        'file',
        'text',
        'file',
      ]);
      expect(await pc.tasks(), hasLength(4));

      Future<void> verify(_Node owner, List<Json> rows) async {
        expect(rows.map((row) => row['kind']), [
          'text',
          'file',
          'text',
          'file',
        ]);
        expect(rows.first['text'], '第一条');
        expect(await owner.attachment(rows[1]).readAsString(), '第二条');
        expect(rows[2]['text'], '第三条');
        expect(await owner.attachment(rows[3]).readAsString(), '第四条');
      }

      Future<void> delivered(_Node peer) async {
        await awaitDrop(() async {
          final rows = await pc.messages(peer);
          return rows.length == 4 &&
              rows.every((row) => ['sent', 'complete'].contains(row['state']));
        });
      }

      await verify(pc, local);
      await delivered(phone);
      await verify(phone, await phone.messages(pc));
      await pc.desk.stop();
      await pc.start();
      await tablet.desk.setActive(true);
      await pc.reconnect(tablet);
      await delivered(tablet);
      final received = await tablet.messages(pc);
      await verify(tablet, received);
      expect(received.map((r) => r['id']), pending.map((r) => r['id']));
    },
  );

  test(
    'missing, deleted, foreign and unavailable messages fail independently per recipient',
    () async {
      final first = await pc.note('有效一');
      await pc.sendFile(pc, '被移走的文件');
      final file = (await pc.messages(pc)).last;
      await pc.attachment(file).delete();
      final deleted = await pc.note('已删除');
      await pc.desk.call('chatDelete', {'device': pc.id, 'id': deleted});
      final last = await pc.note('有效二');
      final foreign = await phone.desk.call('chatSend', {
        'device': pc.id,
        'text': '其他会话',
      });
      await awaitDrop(() async => (await pc.messages(phone)).isNotEmpty);
      final unknown = randomKey();
      final result = await pc.forwardMany(
        pc,
        [last, deleted, file['id'], first, foreign['id'], randomKey()],
        [pc.id, tablet.id, unknown],
      );
      expect(result['count'], 4);
      expect(result['failed'], 14);
      expect(result['saved'], 2);
      final details = List<Json>.from(result['results']);
      expect(details, hasLength(18));
      expect(
        details.where((row) => row['ok'] == true).map((row) => row['id']),
        [first, first, last, last],
      );
      expect(
        details
            .where((r) => r['ok'] == false)
            .every((r) => r['error'] is String && r['error'].isNotEmpty),
        isTrue,
      );
      expect(
        details
            .where((r) => r['device'] == unknown)
            .every((r) => r['ok'] == false),
        isTrue,
      );
      await awaitDrop(() async => (await tablet.messages(pc)).length == 2);
      expect((await tablet.messages(pc)).map((r) => r['text']), ['有效一', '有效二']);
      expect((await phone.messages(pc)), hasLength(1));
      expect(await pc.tasks(), isEmpty);
    },
  );

  test(
    'selection and delivery bounds are checked before enqueuing anything',
    () async {
      final key = await pc.note('边界');
      final request = <String, dynamic>{
        'device': pc.id,
        'ids': [key],
        'devices': [pc.id],
      };
      for (final extra in <Json>[
        {'ids': []},
        {'ids': null},
        {
          'ids': [key, 7],
        },
        {
          'ids': [key, '../private'],
        },
        {'ids': List.filled(101, key)},
        {'id': key},
        {'device': randomKey()},
        {
          'ids': [key, randomKey()],
          'devices': [pc.id, ...List.generate(256, (_) => randomKey())],
        },
      ]) {
        await expectLater(
          pc.desk.call('chatForward', {...request, ...extra}),
          throwsFormatException,
        );
      }
      expect(await pc.messages(pc), hasLength(1));
      final valid = await pc.forwardMany(
        pc,
        List.filled(100, key),
        List.filled(512, pc.id),
      );
      expect(valid['count'], 1);
      expect(valid['saved'], 1);
      expect(await pc.messages(pc), hasLength(2));
    },
  );

  test(
    'forward selection crosses history pages and skips one failed file commit',
    () async {
      final old = await pc.note('很早的记录');
      for (var i = 0; i < 100; i++) {
        await pc.note('未选择 $i');
      }
      await pc.sendFile(pc, '不可入队');
      final file = (await pc.messages(pc)).last;
      final latest = await pc.note('最后的记录');
      pc.rejectCommit = true;
      final result = await pc.forwardMany(
        pc,
        [latest, file['id'], old],
        [pc.id],
      );
      pc.rejectCommit = false;
      expect(result['count'], 2);
      expect(result['failed'], 1);
      final details = List<Json>.from(result['results']);
      expect(details.map((row) => row['id']), [old, file['id'], latest]);
      expect(details.map((row) => row['ok']), [true, false, true]);
      expect(
        (await pc.messages(pc)).reversed.take(2).map((row) => row['text']),
        ['最后的记录', '很早的记录'],
      );
      expect(await pc.attachment(file).readAsString(), '不可入队');
      expect(await pc.tasks(), isEmpty);
    },
  );

  test(
    'single deletion only removes the local copy and revokes preview tickets',
    () async {
      await phone.sendFile(pc, 'private attachment');
      await awaitDrop(
        () async =>
            (await pc.messages(phone)).firstOrNull?['state'] == 'complete',
      );
      final row = (await pc.messages(phone)).single;
      final args = {'device': phone.id, 'id': row['id']};
      final preview = await pc.desk.call('chatPreview', args);
      final file = pc.attachment(row);
      expect(file.existsSync(), isTrue);
      await pc.desk.call('chatDelete', args);
      expect(file.existsSync(), isFalse);
      expect(await pc.messages(phone), isEmpty);
      expect(await phone.messages(pc), hasLength(1));
      await expectLater(
        pc.desk.call('chatPreview', args),
        throwsFormatException,
      );
      final client = HttpClient();
      try {
        final response = await (await client.getUrl(
          Uri.parse(preview['url']),
        )).close();
        expect(response.statusCode, isNot(200));
        await response.drain<void>();
      } finally {
        client.close(force: true);
      }
    },
  );

  test(
    'deleting an offline friend clears both chats on rejoin, retaining other copies',
    () async {
      await phone.sendFile(pc, 'shared content');
      await awaitDrop(
        () async =>
            (await pc.messages(phone)).firstOrNull?['state'] == 'complete',
      );
      final received = (await pc.messages(phone)).single;
      final source = (await phone.messages(pc)).single;
      await pc.forward(phone, received, [pc.id, tablet.id]);
      final saved = (await pc.messages(pc)).single;
      final unrelated = pc.file('export.txt');
      await pc.attachment(received).copy(unrelated.path);
      await phone.desk.setActive(false);
      await pc.desk.check(phone.id);
      await pc.desk.call('removeContact', {'device': phone.id});
      expect(pc.desk.trusted.containsKey(phone.id), isFalse);
      expect(await pc.messages(phone), isEmpty);
      expect(pc.attachment(received).existsSync(), isFalse);
      expect(phone.attachment(source).existsSync(), isTrue);
      await phone.desk.setActive(true);
      pc.desk.notice(phone.desk.hello, '127.0.0.1');
      phone.desk.notice(pc.desk.hello, '127.0.0.1');
      await awaitDrop(
        () async =>
            !phone.desk.trusted.containsKey(pc.id) &&
            (await phone.messages(pc)).isEmpty &&
            !phone.attachment(source).existsSync(),
      );
      expect(pc.desk.trusted.containsKey(tablet.id), isTrue);
      expect(pc.attachment(saved).readAsStringSync(), 'shared content');
      expect(unrelated.readAsStringSync(), 'shared content');
      expect(await pc.messages(tablet), hasLength(1));
    },
  );

  test(
    'received and authored texts use distinct IDs and the durable outbox',
    () async {
      const text = '原文 🌐 https://example.com/';
      final sent = await phone.desk.call('chatSend', {
        'device': pc.id,
        'text': text,
      });
      await awaitDrop(() async => (await pc.messages(phone)).isNotEmpty);
      final source = (await pc.messages(phone)).single;
      expect(source['id'], sent['id']);
      await tablet.desk.setActive(false);
      await pc.desk.check(tablet.id);
      final unknown = randomKey();
      final result = await pc.forward(phone, source, [
        pc.id,
        tablet.id,
        unknown,
        pc.id,
        tablet.id,
      ]);
      expect(result['count'], 2);
      expect(result['saved'], 1);
      expect(result['failed'], 1);
      final results = List<Json>.from(result['results']);
      expect(results.map((r) => r['device']), [pc.id, tablet.id, unknown]);
      expect(results.map((r) => r['ok']), [true, true, false]);
      expect(results.last['error'], isNotEmpty);
      final local = (await pc.messages(pc)).single;
      final pending = (await pc.messages(tablet)).single;
      expect(local['state'], 'sent');
      expect(pending['state'], 'sending');
      expect(local['text'], text);
      expect(pending['text'], text);
      expect({local['id'], pending['id'], sent['id']}, hasLength(3));
      await pc.desk.stop();
      await pc.start();
      await tablet.desk.setActive(true);
      await pc.reconnect(tablet);
      await awaitDrop(
        () async => (await pc.messages(tablet)).single['state'] == 'sent',
      );
      final received = (await tablet.messages(pc)).single;
      expect(received['text'], text);
      expect(received['id'], pending['id']);
      await pc.forward(tablet, pending, [pc.id]);
      expect((await pc.messages(pc)).map((m) => m['text']), [text, text]);
      expect((await phone.messages(pc)), hasLength(1));
    },
  );

  test(
    'a received file gets one durable copy and separate transfer progress',
    () async {
      final payload = '设计稿' * 40000;
      await phone.sendFile(pc, payload);
      await awaitDrop(
        () async =>
            (await pc.messages(phone)).lastOrNull?['state'] == 'complete',
      );
      final original = (await pc.messages(phone)).single;
      await pc.reveal(phone, original);
      expect(
        pc.revealed.single,
        await pc.attachment(original).resolveSymbolicLinks(),
      );
      await tablet.desk.setActive(false);
      await pc.desk.check(tablet.id);
      final result = await pc.forward(phone, original, [
        phone.id,
        tablet.id,
        pc.id,
        tablet.id,
      ]);
      expect(result['count'], 3);
      expect(result['failed'], 0);
      expect(result['saved'], 1);
      final local = (await pc.messages(pc)).single;
      final pending = (await pc.messages(tablet)).single;
      final echoed = (await pc.messages(phone)).last;
      expect({
        local['id'],
        pending['id'],
        echoed['id'],
        original['id'],
      }, hasLength(4));
      expect(pc.attachment(local).path, isNot(pc.attachment(original).path));
      expect(pc.attachment(local).path, pc.attachment(pending).path);
      expect(pc.attachment(local).path, pc.attachment(echoed).path);
      expect(await pc.attachment(original).readAsString(), payload);
      await pc.attachment(original).delete();
      await awaitDrop(
        () async => (await pc.messages(phone)).last['state'] == 'complete',
      );
      final jobs = (await pc.tasks())
          .where((t) => t['batch'] == result['batch'])
          .toList();
      expect(jobs, hasLength(2));
      expect(jobs.map((t) => t['key']).toSet(), {pending['id'], echoed['id']});
      expect(
        jobs.every((t) => t['chat'] == true && t['sharedRef'] == null),
        isTrue,
      );
      expect(
        jobs.singleWhere((t) => t['to'] == phone.id)['done'],
        original['size'],
      );
      expect(jobs.singleWhere((t) => t['to'] == tablet.id)['done'], 0);
      expect(await pc.desk.entries(pc.id, ''), isEmpty);
      await pc.desk.stop();
      await pc.start();
      await tablet.desk.setActive(true);
      await pc.reconnect(tablet);
      await awaitDrop(
        () async => (await pc.messages(tablet)).single['state'] == 'complete',
      );
      final received = (await tablet.messages(pc)).single;
      expect(received['id'], pending['id']);
      expect(received['name'], '中文附件.txt');
      expect(await tablet.attachment(received).readAsString(), payload);
      await pc.forward(tablet, pending, [pc.id]);
      final saved = (await pc.messages(pc)).last;
      expect(await pc.attachment(saved).readAsString(), payload);
      expect(pc.attachment(saved).path, isNot(pc.attachment(local).path));
    },
  );

  test('only local scoped messages can be forwarded or revealed', () async {
    await pc.sendFile(pc, '私有文件');
    final source = (await pc.messages(pc)).single;
    await pc.reveal(pc, source);
    expect(
      pc.revealed.single,
      await pc.attachment(source).resolveSymbolicLinks(),
    );
    await expectLater(pc.reveal(phone, source), throwsFormatException);
    await expectLater(
      pc.forward(phone, source, [pc.id]),
      throwsFormatException,
    );
    await expectLater(
      pc.forward(pc, source, ['../file']),
      throwsFormatException,
    );
    await expectLater(pc.forward(pc, source, []), throwsFormatException);
    await expectLater(
      phone.desk.remote(pc.id, 'chatForward', {
        'device': pc.id,
        'id': source['id'],
        'devices': [phone.id],
      }),
      throwsFormatException,
    );
    expect(await phone.messages(pc), isEmpty);
    await pc.forward(pc, source, [phone.id]);
    await awaitDrop(
      () async => (await pc.messages(phone)).lastOrNull?['state'] == 'complete',
    );
    final outgoing = (await pc.messages(phone)).single;
    final incoming = (await phone.messages(pc)).single;
    await expectLater(phone.reveal(pc, incoming), throwsFormatException);
    expect(phone.revealed, isEmpty);
    await expectLater(
      tablet.desk.request(
        pc.id,
        'file',
        path: outgoing['name'],
        headers: {'x-sync-chat': outgoing['id']},
      ),
      throwsFormatException,
    );
    await pc.attachment(source).delete();
    await expectLater(pc.reveal(pc, source), throwsFormatException);
    await expectLater(
      pc.forward(pc, source, [tablet.id]),
      throwsFormatException,
    );
    expect(await pc.messages(tablet), isEmpty);
    expect(await tablet.messages(pc), isEmpty);
    expect(pc.revealed, hasLength(1));
  });

  test(
    'an unaccepted, declined or modified attachment cannot be forwarded',
    () async {
      await pc.desk.call('autoReceive', {'device': phone.id, 'enabled': false});
      await phone.sendFile(pc, 'abc');
      await awaitDrop(() async => (await pc.messages(phone)).isNotEmpty);
      final offer = (await pc.messages(phone)).single;
      await expectLater(
        pc.forward(phone, offer, [pc.id]),
        throwsFormatException,
      );
      await expectLater(pc.reveal(phone, offer), throwsFormatException);
      await pc.desk.call('answer', {'offer': offer['offer'], 'accept': false});
      await expectLater(
        pc.forward(phone, offer, [pc.id]),
        throwsFormatException,
      );
      await pc.desk.call('autoReceive', {'device': phone.id, 'enabled': true});
      await phone.sendFile(pc, 'abc');
      await awaitDrop(
        () async => (await pc.messages(phone)).last['state'] == 'complete',
      );
      final latest = (await pc.messages(phone)).last;
      await pc.attachment(latest).writeAsString('xyz');
      await expectLater(
        pc.forward(phone, latest, [pc.id]),
        throwsFormatException,
      );
      expect(await pc.messages(pc), isEmpty);
      expect(pc.revealed, isEmpty);
      await pc.desk.call('forget', {'device': phone.id});
      await expectLater(
        pc.forward(phone, latest, [pc.id]),
        throwsFormatException,
      );
    },
  );

  test(
    'a failed queue commit rolls back the entire forward and can be retried',
    () async {
      await pc.sendFile(pc, '回滚测试');
      final source = (await pc.messages(pc)).single;
      pc.rejectCommit = true;
      await expectLater(
        pc.forward(pc, source, [pc.id, tablet.id]),
        throwsA(isA<FileSystemException>()),
      );
      pc.rejectCommit = false;
      expect(await pc.tasks(), isEmpty);
      expect(await pc.messages(tablet), isEmpty);
      expect(await pc.messages(pc), hasLength(1));
      final retained = await Directory(p.join(pc.chat.path, 'Files'))
          .list(recursive: true, followLinks: false)
          .where((f) => f is File)
          .toList();
      expect(retained, hasLength(1));
      expect(await pc.attachment(source).readAsString(), '回滚测试');
      await pc.forward(pc, source, [tablet.id]);
      await awaitDrop(
        () async =>
            (await pc.messages(tablet)).lastOrNull?['state'] == 'complete',
      );
      expect(
        await tablet
            .attachment((await tablet.messages(pc)).single)
            .readAsString(),
        '回滚测试',
      );
      expect(await pc.messages(pc), hasLength(1));
    },
  );
}
