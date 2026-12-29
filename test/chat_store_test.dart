import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/chat_store.dart';
import 'package:sync_everything/engine/storage.dart' show Json;

void main() {
  late Directory temp;
  late Directory root;
  late ChatStore store;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('syncdesk-chat-');
    root = Directory(p.join(temp.path, '用户名', 'Chats'));
    store = ChatStore(root);
    await store.open();
  });

  tearDown(() async {
    store.close();
    await temp.delete(recursive: true);
  });

  test(
    'a linked chat directory cannot redirect history into a share',
    () async {
      final shared = await Directory(p.join(temp.path, 'shared')).create();
      final link = await Link(
        p.join(temp.path, 'redirect'),
      ).create(shared.path);
      final redirected = ChatStore(Directory(link.path));
      try {
        await expectLater(
          redirected.open(),
          throwsA(isA<FileSystemException>()),
        );
        expect(await shared.list().isEmpty, isTrue);
      } finally {
        redirected.close();
        await link.delete();
      }
    },
  );

  Json text(String id, {String peer = 'a', bool mine = false, int at = 1}) => {
    'id': id,
    'peer': peer,
    'at': at,
    'mine': mine,
    'kind': 'text',
    'text': "项目📁\n'; DROP TABLE messages; --",
    'state': mine ? 'sending' : 'received',
    'read': mine,
  };

  List<String> ids(List<Json> rows) =>
      rows.map((r) => r['id'] as String).toList();

  test(
    'offline backlog dispatch reads the oldest text for each peer independently',
    () {
      store.putBatch([
        for (var i = 0; i < 500; i++)
          text('off-$i', peer: 'offline', mine: true, at: 600 - i),
        text('received', peer: 'live'),
        text('one', peer: 'live', mine: true),
        text('two', peer: 'live', mine: true),
      ]);
      expect(store.nextText('none'), isNull);
      expect(store.nextText('live')?['id'], 'one');
      expect(store.nextText('offline')?['id'], 'off-0');
      store.update('one', 'live', {'state': 'sent'});
      expect(store.nextText('live')?['id'], 'two');
      store.failPendingTexts('offline');
      expect(store.nextText('offline'), isNull);
      expect(store.get('off-499', 'offline')?['state'], 'error');
      expect(store.pending().single['id'], 'two');
    },
  );

  test('share imports roll back together and replay exactly once', () async {
    final rows = [text('one'), text('two', peer: 'b')];
    Iterable<Json> interrupted() sync* {
      yield rows.first;
      throw StateError('interrupted');
    }

    expect(() => store.putBatch(interrupted()), throwsStateError);
    expect(store.summaries(), isEmpty);
    expect(store.list('a'), isEmpty);
    store.putBatch(rows);
    store.read('a');
    store.close();
    await store.open();
    store.putBatch(rows);
    expect(ids(store.summaries()), ['two', 'one']);
    expect(store.list('a').single['read'], isTrue);
    expect(store.list('b').single, rows.last);
  });

  test('writes a private SQLite file and reopens Unicode history', () async {
    final message = text("x'?");
    store.put(message);
    store.close();
    store.close();
    expect(() => store.list('a'), throwsStateError);
    final db = File(p.join(root.path, 'messages.sqlite'));
    expect(
      String.fromCharCodes((await db.readAsBytes()).take(16)),
      'SQLite format 3\x00',
    );
    store = ChatStore(root);
    await Future.wait([store.open(), store.open()]);
    expect(store.get(message['id'], 'a'), message);
    expect(store.get(message['id'], "a' OR 1=1"), isNull);
    expect(store.get('unknown', 'a'), isNull);
  });

  test(
    'retransmissions stay read without changing peer order or history',
    () async {
      final original = text('same');
      store.put(original);
      store.put(text('next'));
      store.put(text('same', peer: 'b'));
      store.read('a');
      store.put({...original, 'text': 'must be ignored', 'at': 10000});
      expect(store.get('same', 'a'), {...original, 'read': true});
      expect(store.get('same', 'b'), text('same', peer: 'b'));
      expect(ids(store.summaries()), ['same', 'next']);
      expect(store.summaries().map((row) => row['unread']), [1, 0]);
      store.close();
      await store.open();
      expect(store.summaries().map((row) => row['unread']), [1, 0]);
      expect(ids(store.list('a')), ['same', 'next']);
    },
  );

  test('cursor is exclusive and local to the peer, not a sender timestamp', () {
    for (int i = 1; i <= 6; i++) {
      store.put(text('m$i', at: 100 - i));
      store.put(text('m$i', peer: 'b'));
    }
    store.put(text('private', peer: 'b'));
    expect(ids(store.list('a', limit: 2)), ['m5', 'm6']);
    expect(ids(store.list('a', limit: 2, before: 'm5')), ['m3', 'm4']);
    expect(ids(store.list('a', before: 'm3')), ['m1', 'm2']);
    expect(store.list('a', before: 'm1'), isEmpty);
    expect(store.list('a', before: 'unknown'), isEmpty);
    expect(store.list('a', before: 'private'), isEmpty);
    expect(store.list('a', limit: 0), isEmpty);
    expect(store.list('a', limit: -1), isEmpty);
  });

  test(
    'only outgoing text awaiting delivery is replayed after restart',
    () async {
      store.put(text('pending', mine: true));
      store.put(text('sent', mine: true));
      store.put({...text('incoming'), 'state': 'sending'});
      store.put({...text('file', mine: true), 'kind': 'file'});
      store.put(text('pending', mine: true, peer: 'b'));
      store.update('sent', 'a', {'state': 'sent'});
      expect(store.pending().map((r) => r['peer']), ['a', 'b']);
      store.update('pending', 'a', {'state': 'error'});
      store.close();
      await store.open();
      expect(store.pending(), [text('pending', mine: true, peer: 'b')]);
      expect(store.get('sent', 'a')?['state'], 'sent');
      expect(store.get('pending', 'a')?['state'], 'error');
    },
  );

  test('attachment updates retain identity, metadata and unread status', () {
    final file = {
      'id': 'f',
      'peer': 'a',
      'at': 1234,
      'kind': 'file',
      'name': '附件.zip',
      'time': 12345678,
      'size': 12 * 1024 * 1024 * 1024,
      'state': 'waiting',
      'mine': false,
      'read': false,
    };
    store.put(text('first'));
    store.put(file);
    store.update('f', 'a', {
      'id': 'bad',
      'peer': 'b',
      'at': 0,
      'mine': true,
      'kind': 'text',
      'key': 'task-id',
      'state': 'running',
    });
    store.update('f', 'a', {'state': 'complete', 'path': '目录/附件.zip'});
    store.update('f', 'b', {'state': 'error'});
    final result = {
      ...file,
      'key': 'task-id',
      'state': 'complete',
      'path': '目录/附件.zip',
    };
    expect(store.get('f', 'a'), result);
    expect(store.summaries().single, {...result, 'unread': 2});
    store.update('f', 'a', {'read': true});
    expect(store.summaries().single['unread'], 1);
    store.read('a');
    expect(store.summaries().single['unread'], 0);
    expect(store.list('b'), isEmpty);
  });
}
