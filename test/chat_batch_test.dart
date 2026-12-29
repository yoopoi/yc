import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/chat_store.dart';
import 'package:sync_everything/engine/storage.dart';

import 'drop_fixture.dart';

class _Client extends DropNode {
  _Client(Directory sandbox, String platform)
    : chat = Directory(p.join(sandbox.path, platform, 'Chats')),
      super(Directory(p.join(sandbox.path, platform, 'Share')), platform);

  final Directory chat;
  final drags = <Json>[];
  bool dropped = true;

  @override
  Future<dynamic> native(String op, Json args) async {
    if (op == 'info') {
      return {...await super.native(op, args) as Json, 'chatRoot': chat.path};
    }
    if (op == 'dragChatFiles') {
      drags.add(args);
      return dropped;
    }
    return super.native(op, args);
  }

  Future<List<Json>> messages(_Client peer) async {
    final page = await desk.call('chatList', {'device': peer.id});
    return List<Json>.from(page['messages']);
  }

  Future<void> sendFile(_Client peer, String name) async {
    await file(name).writeAsString(name);
    final item = (await desk.entries(
      id,
      '',
    )).singleWhere((e) => e['name'] == name);
    await desk.call('chatSend', {
      'device': peer.id,
      'items': [item],
    });
  }

  Future<Json> received(_Client sender, {bool pending = false}) async {
    Json? row;
    await awaitDrop(() async {
      row = (await messages(sender))
          .where(
            (m) =>
                m['mine'] == false &&
                (pending ? m['offer'] != null : m['state'] == 'complete'),
          )
          .firstOrNull;
      return row != null;
    });
    return row!;
  }

  File copy(Json row) => File(
    p.join(
      chat.path,
      'Files',
      row['localAttachment'] == null ? row['peer'] : id,
      row['localAttachment'] ?? row['id'],
      row['name'],
    ),
  );

  Future<Json> drag(_Client peer, List<Json> rows) => desk.call('chatDragOut', {
    'device': peer.id,
    'ids': [for (final row in rows) row['id']],
  });
}

void main() {
  late Directory sandbox;
  late _Client pc, phone;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('syncdesk-chat-batch-');
    pc = _Client(sandbox, 'Windows');
    phone = _Client(sandbox, 'Android');
    await Future.wait([pc.start(), phone.start()]);
    await pc.pair(phone);
  });

  tearDown(() async {
    await Future.wait([pc.desk.stop(), phone.desk.stop()]);
    final resolved = await sandbox.resolveSymbolicLinks();
    if (p.isWithin(
          await Directory.systemTemp.resolveSymbolicLinks(),
          resolved,
        ) &&
        p.basename(resolved).startsWith('syncdesk-chat-batch-')) {
      await sandbox.delete(recursive: true);
    }
  });

  test(
    'desktop drag and cancel use private notebook copies, leaving originals alone',
    () async {
      await pc.sendFile(pc, '一 号.txt');
      await pc.sendFile(pc, '二号.md');
      final rows = await pc.messages(pc);
      expect(rows, hasLength(2));
      final paths = [
        for (final row in rows) await pc.copy(row).resolveSymbolicLinks(),
      ];
      await pc.file('一 号.txt').writeAsString('changed after sharing');
      expect(await pc.drag(pc, [...rows, rows.last]), {'dropped': true});
      expect(pc.drags.single, {'paths': paths});
      pc.dropped = false;
      expect(await pc.drag(pc, [rows.last]), {'dropped': false});
      expect(pc.drags.last, {
        'paths': [paths.last],
      });
      expect(await pc.file('一 号.txt').readAsString(), 'changed after sharing');
      expect(await pc.file('二号.md').readAsString(), '二号.md');
      for (final row in rows) {
        expect(await pc.copy(row).readAsString(), row['name']);
      }
      expect(await pc.messages(pc), rows);
      expect(await pc.tasks(), isEmpty);
      final note = await pc.desk.call('chatSend', {
        'device': pc.id,
        'text': '笔记',
      });
      final removed = await pc.desk.call('chatDelete', {
        'device': pc.id,
        'ids': [rows.last['id'], note['id'], rows.last['id']],
      });
      expect(removed['count'], 2);
      expect((await pc.messages(pc)).single['id'], rows.first['id']);
      expect(await pc.copy(rows.last).exists(), isFalse);
      expect(await pc.file('二号.md').readAsString(), '二号.md');
    },
  );

  test(
    'only Windows can drag sent and fully received files from a friend',
    () async {
      await phone.sendFile(pc, '来自手机.txt');
      final incoming = await pc.received(phone);
      await pc.sendFile(phone, '来自电脑.txt');
      final onPhone = await phone.received(pc);
      final outgoing = (await pc.messages(
        phone,
      )).singleWhere((m) => m['mine'] == true);
      expect(await pc.drag(phone, [incoming, outgoing]), {'dropped': true});
      expect(pc.drags.single, {
        'paths': [
          await pc.copy(incoming).resolveSymbolicLinks(),
          await pc.copy(outgoing).resolveSymbolicLinks(),
        ],
      });
      await expectLater(phone.drag(pc, [onPhone]), throwsFormatException);
      expect(phone.drags, isEmpty);
      expect(await phone.copy(onPhone).readAsString(), '来自电脑.txt');
      expect(await pc.copy(incoming).readAsString(), '来自手机.txt');
    },
  );

  test(
    'paths, single IDs, text, stale files and foreign selections never reach native drag',
    () async {
      await pc.sendFile(pc, '本机.txt');
      final local = (await pc.messages(pc)).single;
      final token = local['id'];
      final text = await pc.desk.call('chatSend', {
        'device': pc.id,
        'text': '笔记',
      });
      await phone.sendFile(pc, '其他会话.txt');
      final foreign = await pc.received(phone);
      final forged = [p.join(pc.chat.path, 'messages.sqlite')];
      await expectLater(
        pc.desk.call('chatDragOut', {
          'ids': [token],
        }),
        throwsFormatException,
      );
      for (final args in <Json>[
        {},
        {'id': token},
        {'paths': forged},
        {
          'id': token,
          'ids': [token],
        },
        {
          'paths': forged,
          'ids': [token],
        },
        {'ids': []},
        {'ids': token},
        {
          'ids': [token, '../Files'],
        },
        {
          'ids': [token, null],
        },
        {
          'ids': [token, text['id']],
        },
        {
          'ids': [token, foreign['id']],
        },
        {
          'ids': [token, randomKey()],
        },
      ]) {
        await expectLater(
          pc.desk.call('chatDragOut', {'device': pc.id, ...args}),
          throwsFormatException,
          reason: '$args',
        );
      }
      await expectLater(pc.drag(phone, [local]), throwsFormatException);
      final missing = pc.copy(local);
      await missing.delete();
      await expectLater(pc.drag(pc, [local]), throwsFormatException);
      await Directory(missing.path).create();
      await expectLater(pc.drag(pc, [local]), throwsFormatException);
      expect(pc.drags, isEmpty);
      expect(await pc.file('本机.txt').readAsString(), '本机.txt');
      expect(await pc.copy(foreign).exists(), isTrue);
    },
  );

  test(
    '100 valid attachments form one drag, 101 cannot be dragged or deleted',
    () async {
      // Seed distinct private files and persisted messages, avoiding 101 transfers.
      final rows = <Json>[];
      for (var i = 0; i < 101; i++) {
        final row = <String, dynamic>{
          'id': randomKey(),
          'peer': pc.id,
          'name': '$i.dat',
          'at': i,
          'state': 'complete',
          'mine': true,
          'kind': 'file',
          'size': 1,
        };
        final file = await pc.copy(row).create(recursive: true);
        await file.writeAsString('x');
        row['time'] = (await file.lastModified()).millisecondsSinceEpoch;
        rows.add(row);
      }
      final store = ChatStore(pc.chat);
      await store.open();
      try {
        store.putBatch(rows);
      } finally {
        store.close();
      }
      await expectLater(pc.drag(pc, rows), throwsFormatException);
      await expectLater(
        pc.desk.call('chatDelete', {
          'device': pc.id,
          'ids': [for (final row in rows) row['id']],
        }),
        throwsFormatException,
      );
      expect(pc.drags, isEmpty);
      final selected = rows.take(100).toList();
      expect(await pc.drag(pc, selected), {'dropped': true});
      expect(pc.drags.single, {
        'paths': [
          for (final row in selected) await pc.copy(row).resolveSymbolicLinks(),
        ],
      });
      expect(await pc.copy(rows.last).exists(), isTrue);
    },
  );

  test(
    'validate an entire batch before declining offers or deleting attachments',
    () async {
      await phone.sendFile(pc, '已下载.txt');
      final file = await pc.received(phone);
      await pc.desk.call('autoReceive', {'device': phone.id, 'enabled': false});
      await phone.sendFile(pc, '等待确认.txt');
      final pending = await pc.received(phone, pending: true);
      // A stray file at the expected location must not bypass receipt state.
      await pc.copy(pending).create(recursive: true);
      await pc.copy(pending).writeAsString('not yet verified');
      final note = await pc.desk.call('chatSend', {
        'device': pc.id,
        'text': '其他会话',
      });
      await expectLater(pc.drag(phone, [file, pending]), throwsFormatException);
      expect(pc.drags, isEmpty);
      final ids = [pending['id'], file['id']];
      for (final args in <Json>[
        {'ids': []},
        {'id': file['id'], 'ids': ids},
        {
          'ids': [...ids, 'bad'],
        },
        {
          'ids': [...ids, note['id']],
        },
        {
          'ids': [...ids, randomKey()],
        },
      ]) {
        await expectLater(
          pc.desk.call('chatDelete', {'device': phone.id, ...args}),
          throwsFormatException,
        );
        final remaining = await pc.messages(phone);
        expect(remaining, hasLength(2));
        expect(remaining.last['offer'], pending['offer']);
        expect(await pc.copy(file).exists(), isTrue);
      }
      await pc.desk.call('chatDelete', {'device': phone.id, 'ids': ids});
      expect(await pc.messages(phone), isEmpty);
      expect(await pc.copy(file).exists(), isFalse);
      expect((await pc.messages(pc)).single['id'], note['id']);
      final sender = await phone.messages(pc);
      expect(sender, hasLength(2));
      for (final row in sender) {
        expect(await phone.copy(row).readAsString(), row['name']);
      }
      await pc.desk.call('chatDelete', {'device': pc.id, 'id': note['id']});
      expect(await pc.messages(pc), isEmpty);
    },
  );

  test(
    'deleting mixed messages keeps a forwarded copy in another chat and on the peer',
    () async {
      await phone.sendFile(pc, '共享副本.txt');
      final received = await pc.received(phone);
      await pc.desk.call('chatForward', {
        'device': phone.id,
        'id': received['id'],
        'devices': [pc.id, phone.id],
      });
      final onPhone = await phone.received(pc);
      final local = (await pc.messages(pc)).single;
      await awaitDrop(
        () async => (await pc.messages(
          phone,
        )).every((row) => row['state'] == 'complete'),
      );
      final forwarded = (await pc.messages(
        phone,
      )).singleWhere((m) => m['mine'] == true);
      expect(pc.copy(forwarded).path, pc.copy(local).path);
      expect(await pc.drag(phone, [forwarded]), {'dropped': true});
      expect(pc.drags.single, {
        'paths': [await pc.copy(local).resolveSymbolicLinks()],
      });
      await pc.desk.call('chatDelete', {
        'device': phone.id,
        'ids': [received['id'], forwarded['id']],
      });
      expect(await pc.messages(phone), isEmpty);
      expect(await pc.copy(received).exists(), isFalse);
      expect(await pc.copy(local).readAsString(), '共享副本.txt');
      expect(await pc.drag(pc, [local]), {'dropped': true});
      await pc.desk.call('chatDelete', {'device': pc.id, 'id': local['id']});
      expect(await pc.copy(local).exists(), isFalse);
      expect(await phone.copy(onPhone).readAsString(), '共享副本.txt');
      expect(await phone.messages(pc), hasLength(2));
      expect(await phone.file('共享副本.txt').readAsString(), '共享副本.txt');
    },
  );
}
