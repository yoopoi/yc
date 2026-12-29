import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:sync_everything/engine/chat_store.dart';
import 'package:sync_everything/engine/storage.dart';

void main() {
  late Directory root;
  late ChatStore store;
  final peer = randomKey(), other = randomKey(), self = randomKey();
  Json message(
    String id, {
    String? from,
    bool read = false,
    bool mine = false,
  }) => {
    'peer': from ?? peer,
    'id': id,
    'read': read,
    'mine': mine,
    'at': 123,
    'state': mine ? 'sent' : 'received',
    'kind': 'text',
    'text': '项目进度',
  };
  int unread(String device) =>
      store.summaries().singleWhere((row) => row['peer'] == device)['unread'];
  setUp(() async {
    root = await Directory.systemTemp.createTemp('chat-receipts-');
    store = ChatStore(root);
    await store.open();
  });
  tearDown(() async {
    store.close();
    await root.delete(recursive: true);
  });

  test(
    'large conversation cleanup leaves unrelated writes and receipts intact',
    () async {
      final file = randomKey();
      final attachment = File(
        p.join(root.path, 'Files', peer, file, 'note.txt'),
      );
      await attachment.parent.create(recursive: true);
      await attachment.writeAsString('test');
      store.putBatch([
        for (int i = 0; i < 600; i++) ...[
          message(i.toString().padLeft(64, '0')),
          message(i.toString().padLeft(64, '0'), from: other),
        ],
        {
          ...message(file),
          'name': 'note.txt',
          'kind': 'file',
          'size': 4,
          'state': 'complete',
        },
      ]);
      store.read(other);
      final deleting = store.eraseConversation(peer, self);
      final next = randomKey();
      store.put(message(next, from: other));
      expect(store.list(other).last['id'], next);
      await deleting;
      expect(store.list(peer), isEmpty);
      expect(unread(other), 1);
      expect(await attachment.exists(), isFalse);
      store.close();
      await store.open();
      expect(store.summaries().single['peer'], other);
      expect(unread(other), 1);
      expect(store.get(next, other)?['read'], isFalse);
    },
  );

  test(
    'older chat schema upgrades receipts without rewriting messages',
    () async {
      final first = randomKey(), second = randomKey();
      store.putBatch([
        message(first, read: true),
        message(second),
        message(first, from: other),
      ]);
      store.close();
      final db = sqlite3.open(p.join(root.path, 'messages.sqlite'));
      try {
        db.execute('''
        DROP TRIGGER advance_chat;
        DROP TRIGGER remove_unread;
        DROP TRIGGER change_unread;
        ALTER TABLE conversations DROP COLUMN read_through;
        ALTER TABLE conversations DROP COLUMN unread;
        CREATE TRIGGER advance_chat AFTER INSERT ON messages BEGIN
          INSERT INTO conversations(peer,latest) VALUES (NEW.peer,NEW.seq)
          ON CONFLICT(peer) DO UPDATE SET latest=excluded.latest;
        END;
      ''');
        // A legacy DB may contain escaped JSON. A byte-level prefilter must
        // not hide the decoded text, nor match arbitrary metadata.
        db.execute(
          r'''UPDATE messages SET body='{"text":"\u9879\u76ee进度","extra":"备注内容"}'
        WHERE peer=? AND id=?''',
          [peer, second],
        );
      } finally {
        db.close();
      }
      await store.open();
      expect(unread(peer), 1);
      expect(unread(other), 1);
      expect(store.get(first, peer)?['read'], isTrue);
      store.put(message(randomKey()));
      expect(unread(peer), 2);
      store.read(peer);
      store.close();
      await store.open();
      expect(unread(peer), 0);
      expect(unread(other), 1);
      expect(store.get(second, peer)?['read'], isTrue);
      expect(store.list(peer).every((m) => m['read'] == true), isTrue);
      final page = await store.search({'query': '项目进度'}, {peer, other});
      final rows = List<Json>.from(page['messages']);
      expect(rows, hasLength(4));
      expect(rows.where((m) => m['read'] == true), hasLength(3));
      final hidden = await store.search({'query': '备注内容'}, {peer, other});
      expect(hidden['messages'], isEmpty);
    },
  );

  test(
    'reused latest sequence, explicit read patches and rollbacks are isolated',
    () async {
      final first = randomKey(), second = randomKey(), last = randomKey();
      store.putBatch([message(first), message(second), message(last)]);
      store.read(peer);
      store.read(peer);
      await store.eraseMessage(peer, self, last);
      final replacement = randomKey();
      store.put(message(replacement));
      store.put(message(replacement));
      store.put(message(randomKey(), mine: true));
      expect(store.get(replacement, peer)?['read'], isFalse);
      expect(unread(peer), 1);
      store.update(first, peer, {'read': false});
      expect(unread(peer), 2);
      expect(store.get(second, peer)?['read'], isTrue);
      store.update(second, peer, {'read': false});
      expect(unread(peer), 3);
      store.update(second, peer, {'read': true});
      expect(unread(peer), 2);
      await expectLater(
        store.eraseMessages(peer, self, [first, randomKey()]),
        throwsFormatException,
      );
      expect(unread(peer), 2);
      await store.eraseMessages(peer, self, [first, second]);
      expect(unread(peer), 1);
      await store.eraseConversation(peer, self);
      expect(store.summaries(), isEmpty);
      store.put(message(first));
      expect(unread(peer), 1);
      expect(store.summaries().single['read'], isFalse);
      store.read(peer);
      expect(store.summaries().single['read'], isTrue);
    },
  );
}
