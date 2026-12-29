import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:sync_everything/engine/chat_store.dart';
import 'package:sync_everything/engine/storage.dart';

void main() {
  final self = 'a' * 64, peer = 'b' * 64, other = 'c' * 64;
  const name = '试验 照片.jpg';
  late Directory temp, root, files;
  late ChatStore store;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('syncdesk-chat-purge-');
    root = Directory(p.join(temp.path, 'Chats'));
    files = await Directory(p.join(root.path, 'Files')).create(recursive: true);
    store = ChatStore(root);
    await store.open();
  });

  tearDown(() async {
    store.close();
    await temp.delete(recursive: true);
  });

  Database inspect() => sqlite3.open(p.join(root.path, 'messages.sqlite'));

  Json attachment(String device, String id, {bool mine = true, String? ref}) =>
      {
        'peer': device,
        'id': id,
        'at': 1,
        'kind': 'file',
        'state': 'complete',
        'mine': mine,
        'name': name,
        'localAttachment': ?ref,
      };

  Json text(String device, String id, {bool mine = false}) => {
    'peer': device,
    'id': id,
    'at': 2,
    'kind': 'text',
    'text': '消息',
    'state': mine ? 'sending' : 'received',
    'mine': mine,
  };

  Future<File> write(String owner, String token) async {
    final file = File(p.join(files.path, owner, token, name));
    await file.parent.create(recursive: true);
    return file.writeAsString('test');
  }

  test(
    'conversation erasure only removes matching rows and exact private copies',
    () async {
      final token = randomKey(), received = randomKey();
      final sent = await write(peer, token);
      final incoming = await write(peer, received);
      final sibling = await File(
        p.join(sent.parent.path, '另存的副本.jpg'),
      ).writeAsString('keep');
      final exported = await File(
        p.join(temp.path, name),
      ).writeAsString('keep');
      final foreign = await write(other, token);
      final orphan = await write(peer, randomKey());
      final saved = await write(self, received);
      store.putBatch([
        {...attachment(peer, token), 'path': exported.path},
        // A remote row cannot redirect cleanup to a local copy.
        attachment(peer, received, mine: false, ref: received),
        text(peer, randomKey(), mine: true),
        attachment(other, token),
        text(other, randomKey(), mine: true),
        attachment(self, received),
      ]);
      await store.eraseConversation(peer, self);
      await store.eraseConversation(peer, self);
      expect(store.list(peer), isEmpty);
      expect(store.summaries().map((r) => r['peer']), [self, other]);
      expect(store.pending().single['peer'], other);
      expect(await sent.exists(), isFalse);
      expect(await incoming.exists(), isFalse);
      for (final file in [sibling, exported, foreign, orphan, saved]) {
        expect(await file.exists(), isTrue, reason: file.path);
      }
      store.close();
      await store.open();
      expect(store.list(peer), isEmpty);
      expect(store.list(other), hasLength(2));
      final db = inspect();
      try {
        expect(
          db.select('SELECT * FROM conversations WHERE peer=?', [peer]),
          isEmpty,
        );
        expect(db.select('SELECT * FROM chat_unlink'), isEmpty);
      } finally {
        db.close();
      }
    },
  );

  test(
    'one row updates the latest sequence, unread and pending state',
    () async {
      final first = randomKey(), second = randomKey(), latest = randomKey();
      final file = await write(peer, latest);
      store.putBatch([
        text(peer, first),
        text(peer, second, mine: true),
        text(other, latest),
        attachment(peer, latest, mine: false),
      ]);
      expect(store.summaries().first['unread'], 2);
      await store.eraseMessage(peer, self, second);
      expect(store.pending(), isEmpty);
      expect(store.summaries().first['id'], latest);
      expect(await file.exists(), isTrue);
      await store.eraseMessage(peer, self, latest);
      expect(await file.exists(), isFalse);
      expect(store.get(latest, other), isNotNull);
      expect(store.summaries().map((r) => r['peer']), [other, peer]);
      expect(store.summaries().last['id'], first);
      expect(store.summaries().last['unread'], 1);
      await store.eraseMessage(peer, self, first);
      await store.eraseMessage(peer, self, first);
      expect(store.summaries().single['peer'], other);
    },
  );

  test(
    'a mixed batch updates unread, pending and latest only for its peer',
    () async {
      final kept = randomKey(), pending = randomKey(), read = randomKey();
      final received = randomKey(), sent = randomKey();
      final incoming = await write(peer, received);
      final outgoing = await write(peer, sent);
      final foreign = await write(other, received);
      store.putBatch([
        text(peer, kept),
        text(peer, pending, mine: true),
        text(peer, read),
        attachment(peer, sent),
        attachment(other, received),
        attachment(peer, received, mine: false),
      ]);
      await store.eraseMessages(peer, self, [
        received,
        pending,
        sent,
        read,
        sent,
      ]);
      expect(store.list(peer).single['id'], kept);
      expect(store.pending(), isEmpty);
      expect(store.summaries().map((row) => row['peer']), [other, peer]);
      expect(store.summaries().last['id'], kept);
      expect(store.summaries().last['unread'], 1);
      expect(store.get(received, other), isNotNull);
      expect(await incoming.exists(), isFalse);
      expect(await outgoing.exists(), isFalse);
      expect(await foreign.exists(), isTrue);
    },
  );

  test('batch removal keeps shared copies until all uses are gone', () async {
    final shared = randomKey(), personal = randomKey();
    final first = randomKey(), second = randomKey(), third = randomKey();
    final copy = await write(self, shared);
    final private = await write(self, personal);
    store.putBatch([
      attachment(self, personal),
      attachment(self, shared, ref: shared),
      attachment(peer, first, ref: shared),
      attachment(peer, second, ref: shared),
      attachment(other, third, ref: shared),
    ]);
    await store.eraseMessages(self, self, [personal, shared]);
    expect(await private.exists(), isFalse);
    expect(await copy.exists(), isTrue);
    expect(store.list(self), isEmpty);
    await store.eraseMessages(peer, self, [first, second]);
    expect(await copy.exists(), isTrue);
    await store.eraseMessages(other, self, [third]);
    expect(await copy.exists(), isFalse);
    expect(store.summaries(), isEmpty);
  });

  test(
    'invalid or cross-peer batch IDs leave all rows and jobs intact',
    () async {
      final fileId = randomKey(), note = randomKey(), foreign = randomKey();
      final file = await write(peer, fileId);
      store.putBatch([
        attachment(peer, fileId),
        text(peer, note, mine: true),
        text(other, foreign),
      ]);
      final before = store.summaries();
      for (final ids in <List<String>>[
        [],
        [fileId, '../Files'],
        [fileId, note, foreign],
        [fileId, randomKey()],
      ]) {
        await expectLater(
          store.eraseMessages(peer, self, ids),
          throwsFormatException,
        );
      }
      await expectLater(
        store.eraseMessages('', self, [fileId]),
        throwsFormatException,
      );
      await expectLater(
        store.eraseMessages(peer, '', [fileId]),
        throwsFormatException,
      );
      expect(store.summaries(), before);
      expect(store.list(peer).map((row) => row['id']), [fileId, note]);
      expect(store.pending().single['id'], note);
      expect(await file.exists(), isTrue);
      final db = inspect();
      try {
        expect(db.select('SELECT * FROM chat_unlink'), isEmpty);
      } finally {
        db.close();
      }
    },
  );

  test('the batch limit applies after deduplication', () async {
    final ids = List.generate(101, (i) => i.toRadixString(16).padLeft(64, '0'));
    store.putBatch([for (final id in ids) text(peer, id)]);
    await expectLater(
      store.eraseMessages(peer, self, ids),
      throwsFormatException,
    );
    expect(store.list(peer, limit: 101), hasLength(101));
    await store.eraseMessages(peer, self, [...ids.skip(1), ids.last, ids.last]);
    expect(store.list(peer).single['id'], ids.first);
    expect(store.summaries().single['id'], ids.first);
    await store.eraseMessages(peer, self, [ids.first, ids.first]);
    expect(store.summaries(), isEmpty);
  });

  test(
    'forwarded copies live until the last direct or shared reference is removed',
    () async {
      final ref = randomKey(), saved = randomKey(), second = randomKey();
      final groupCopy = await write(self, ref);
      final localCopy = await write(self, saved);
      final independent = await write(peer, ref);
      store.putBatch([
        attachment(peer, randomKey(), ref: ref),
        attachment(other, second, ref: ref),
        attachment(self, ref, ref: ref),
        attachment(peer, ref, mine: false),
        attachment(peer, randomKey(), ref: saved),
        attachment(self, saved),
      ]);
      await store.eraseConversation(peer, self);
      expect(await independent.exists(), isFalse);
      expect(await groupCopy.exists(), isTrue);
      expect(await localCopy.exists(), isTrue);
      await store.eraseMessage(self, self, ref);
      expect(await groupCopy.exists(), isTrue);
      await store.eraseMessage(other, self, second);
      expect(await groupCopy.exists(), isFalse);
      expect(await localCopy.exists(), isTrue);
      await store.eraseMessage(self, self, saved);
      expect(await localCopy.exists(), isFalse);
      expect(store.summaries(), isEmpty);
    },
  );

  test(
    'invalid IDs and clearing the local notebook are refused before mutating history',
    () async {
      final token = randomKey();
      store.putBatch([text(self, token), text(peer, token)]);
      await expectLater(
        store.eraseConversation(self, self),
        throwsFormatException,
      );
      for (final bad in ['', '../Files', 'A' * 64, '0' * 63, '$peer/..']) {
        await expectLater(
          store.eraseConversation(bad, self),
          throwsFormatException,
        );
        await expectLater(
          store.eraseConversation(peer, bad),
          throwsFormatException,
        );
        await expectLater(
          store.eraseMessage(peer, self, bad),
          throwsFormatException,
        );
      }
      expect(store.summaries(), hasLength(2));
    },
  );

  test(
    'links and malformed attachment metadata never select a deletion target',
    () async {
      final token = randomKey(), safe = randomKey();
      final outside = await Directory(p.join(temp.path, 'outside')).create();
      final original = await File(
        p.join(outside.path, name),
      ).writeAsString('keep');
      final private = await write(self, safe);
      final parent = await Directory(p.join(files.path, peer)).create();
      final link = await Link(p.join(parent.path, token)).create(outside.path);
      try {
        store.putBatch([
          attachment(peer, token),
          attachment(peer, '../$self/$safe'),
          attachment(peer, randomKey(), ref: '../$self/$safe'),
          {...attachment(peer, randomKey()), 'name': original.path},
          {...attachment(peer, randomKey()), 'name': '../../$self/$safe/$name'},
        ]);
        await store.eraseConversation(peer, self);
        expect(store.list(peer), isEmpty);
        expect(await link.exists(), isTrue);
        expect(await original.readAsString(), 'keep');
        expect(await private.exists(), isTrue);
      } finally {
        if (await link.exists()) await link.delete();
      }
    },
  );

  test(
    'transaction failure rolls back the removal and attachment queue together',
    () async {
      final token = randomKey();
      final file = await write(peer, token);
      store.put(attachment(peer, token));
      final db = inspect();
      try {
        db.execute('''
        CREATE TRIGGER reject_purge BEFORE DELETE ON conversations
        BEGIN SELECT RAISE(ABORT, 'stop'); END;
      ''');
        await expectLater(
          store.eraseConversation(peer, self),
          throwsA(isA<SqliteException>()),
        );
        expect(db.select('SELECT * FROM chat_unlink'), isEmpty);
        expect(store.get(token, peer), isNotNull);
        expect(store.summaries().single['id'], token);
        expect(await file.exists(), isTrue);
      } finally {
        db.close();
      }
    },
  );

  test(
    'restart drains interrupted cleanup and rechecks restored references',
    () async {
      final refs = List.generate(32, (_) => randomKey());
      final copies = [for (final ref in refs) await write(self, ref)];
      store.putBatch([
        for (final ref in refs) attachment(peer, randomKey(), ref: ref),
      ]);
      final removal = store.eraseConversation(peer, self);
      // Interrupt at the first yield after the SQL commit, leaving pending jobs.
      store.close();
      await removal;
      final db = inspect();
      late String restored;
      try {
        expect(
          db.select('SELECT * FROM messages WHERE peer=?', [peer]),
          isEmpty,
        );
        restored = db
            .select('SELECT token FROM chat_unlink LIMIT 1')
            .single['token'];
        db.execute(
          '''
        INSERT INTO messages(peer,id,at,mine,kind,state,is_read,body)
        VALUES(?,?,1,1,'file','complete',1,json_object('localAttachment',?,'name',?))
      ''',
          [other, randomKey(), restored, name],
        );
      } finally {
        db.close();
      }
      await store.open();
      for (final (index, file) in copies.indexed) {
        expect(await file.exists(), refs[index] == restored);
      }
      expect(store.list(other).single['localAttachment'], restored);
      await store.eraseConversation(other, self);
      expect(await copies[refs.indexOf(restored)].exists(), isFalse);
    },
  );
}
