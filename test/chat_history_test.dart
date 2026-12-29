import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:sync_everything/chat_types.dart';
import 'package:sync_everything/engine/chat_store.dart';
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

Json _message(
  String peer,
  String value, {
  String? id,
  int at = 99,
  bool file = false,
  bool waiting = false,
}) => {
  'peer': peer,
  'id': id ?? randomKey(),
  'at': at,
  'mine': false,
  'read': false,
  'state': file ? (waiting ? 'waiting' : 'complete') : 'received',
  'kind': file ? 'file' : 'text',
  if (file) 'name': value else 'text': value,
};

List<Json> _rows(Json page) => List<Json>.from(page['messages']);

void main() {
  late Directory temp, root;
  late ChatStore store;
  final a = randomKey(), b = randomKey(), hidden = randomKey();
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('chat-history-');
    root = Directory(p.join(temp.path, '聊天'));
    store = ChatStore(root);
    await store.open();
  });
  tearDown(() async {
    store.close();
    await temp.delete(recursive: true);
  });
  Future<Json> search([Json filters = const {}]) =>
      store.search(filters, {a, b});
  Future<List<String>> names(String category) async => [
    for (final m in _rows(await search({'category': category})))
      (m['name'] ?? m['text']) as String,
  ];

  test('old rows migrate in place and filters never mark them read', () async {
    store.close();
    final db = sqlite3.open(p.join(root.path, 'messages.sqlite'));
    try {
      db.execute('''
        DROP INDEX chat_favorites;
        DROP INDEX chat_recent;
        ALTER TABLE messages DROP COLUMN favorite;
        ALTER TABLE messages DROP COLUMN last_used;
      ''');
      db.execute(
        '''
        INSERT INTO messages(peer,id,at,mine,kind,state,is_read,body)
        VALUES(?,?,138,0,'text','received',0,?)
      ''',
        [a, randomKey(), '{"text":"A_50% 截图 🧭"}'],
      );
    } finally {
      db.close();
    }
    await store.open();
    final row = _rows(await search({'query': 'a_50%'})).single;
    expect(row['text'], 'A_50% 截图 🧭');
    expect(row['favorite'], false);
    expect(row['read'], false);
    expect(store.summaries().single['unread'], 1);
    store.setFavorite(a, row['id'], true);
    store.close();
    await store.open();
    expect(await names('favorites'), ['A_50% 截图 🧭']);
    expect(store.summaries().single['unread'], 1);
  });

  test(
    'global text and filename search respects literal tokens, devices and half-open dates',
    () async {
      store.putBatch([
        _message(a, '50%_app Café 🧭 大图', at: 1),
        _message(b, '50%_APP 截图.PDF', at: 2, file: true),
        _message(b, '50XAapp 截图', at: 3),
        _message(hidden, '50%_app 截图', at: 1),
        for (var i = 0; i < 150; i++) _message(a, '无关记录 i=$i', at: 4),
      ]);
      final matches = _rows(await search({'query': '50%_aPp'}));
      expect(matches.map((m) => m['peer']), [b, a]);
      expect(matches.first['seq'], greaterThan(matches.last['seq']));
      for (final query in ['café', 'CAFÉ', '🧭', '大图']) {
        expect(_rows(await search({'query': query})).single['peer'], a);
      }
      expect(_rows(await search({'query': "' OR 1=1 --"})), isEmpty);
      expect(
        _rows(
          await search({'query': '截图', 'device': b, 'from': 2, 'until': 3}),
        ).single['name'],
        '50%_APP 截图.PDF',
      );
      expect(
        _rows(await search({'query': '50%', 'device': a})).single['text'],
        '50%_app Café 🧭 大图',
      );
      expect(store.summaries().first['unread'], 151);
    },
  );

  test(
    'classifications cover the actual viewers and only actionable links',
    () async {
      const files = [
        'img.HEIC',
        'src.Cr3',
        '图.svg',
        '动图.gif',
        'clip.mov',
        'main.ts',
        'note.md',
        'spec.pptx',
        'data.tar.gz',
        'app.apk',
        'table.py',
        'other.bin',
      ];
      const link = '参考 www.example.com/链接 和 https://example.org';
      store.putBatch([
        for (final file in files) _message(a, file, file: true),
        _message(a, 'data.zip'),
        _message(a, 'https://u:p@example.com'),
        _message(a, link),
      ]);
      expect(await names('image'), ['动图.gif', '图.svg', 'src.Cr3', 'img.HEIC']);
      expect(await names('video'), ['clip.mov']);
      expect(await names('media'), [
        'clip.mov',
        '动图.gif',
        '图.svg',
        'src.Cr3',
        'img.HEIC',
      ]);
      expect(await names('document'), ['spec.pptx', 'note.md']);
      expect(await names('code'), ['table.py', 'main.ts']);
      expect(await names('archive'), ['app.apk', 'data.tar.gz']);
      expect(await names('links'), [link]);
      expect(await names('files'), files.reversed);
      expect(chatFileType('RAW.DNG'), 'image');
      expect(chatFileType('data.pdf'), 'document');
      expect(chatFileType('cmakelists.txt'), 'code');
    },
  );

  test(
    'exclusive cursors survive deletion and new arrivals; malformed filters fail closed',
    () async {
      store.putBatch([for (var i = 0; i < 5; i++) _message(a, 'item $i')]);
      final first = await search({'query': 'item', 'limit': 2});
      final cursor = first['cursor'];
      expect(cursor, isA<String>());
      final older = _rows(first).last;
      store.put(_message(a, 'item 5'));
      await store.eraseMessage(a, b, older['id']);
      final next = await search({'query': 'item', 'cursor': cursor});
      expect(_rows(next).map((e) => e['text']), ['item 2', 'item 1', 'item 0']);
      expect(next['cursor'], isNull);
      for (final filters in <Json>[
        {'cursor': cursor, 'query': 'different'},
        {'cursor': 'bad'},
        {'cursor': true},
        {'from': 10, 'until': 9},
        {'from': 'yesterday'},
        {'device': hidden},
        {'category': "x'"},
        {'limit': 101},
        {'limit': 0},
        {'query': false},
        {'direction': 'newer'},
        {'anchor': randomKey(), 'direction': 'older'},
      ]) {
        await expectLater(search(filters), throwsFormatException);
      }
    },
  );

  test(
    'gallery neighbors skip other peers and unavailable images in either direction',
    () async {
      final focal = _message(a, '3.png', file: true);
      store.putBatch([
        _message(a, '1.png', file: true),
        _message(a, '2.png', file: true),
        focal,
        _message(b, 'peer.png', file: true),
        _message(a, 'other.txt', file: true),
        _message(a, 'pending.gif', file: true, waiting: true),
        _message(a, '4.gif', file: true),
        _message(a, '5.png', file: true),
      ]);
      final args = {
        'device': a,
        'category': 'image',
        'availableOnly': true,
        'anchor': focal['id'],
      };
      final previous = await search({...args, 'direction': 'older'});
      expect(_rows(previous).map((e) => e['name']), ['2.png', '1.png']);
      final next = await search({...args, 'direction': 'newer', 'limit': 1});
      expect(_rows(next).single['name'], '4.gif');
      final last = await search({
        ...args,
        'direction': 'newer',
        'cursor': next['cursor'],
      });
      expect(_rows(last).single['name'], '5.png');
    },
  );

  test(
    'recent and favorite metadata stays separate for identical message ids and follows deletion',
    () async {
      final id = randomKey();
      final first = _message(a, 'older.gif', id: id, file: true);
      final second = _message(a, 'new.gif', file: true);
      final third = _message(a, 'third.gif', file: true);
      store.putBatch([
        first,
        second,
        third,
        _message(b, 'other.gif', id: id, file: true),
      ]);
      store.setFavorite(a, id, true);
      store.markUsed(a, id, 50);
      store.markUsed(a, second['id'], 10);
      store.markUsed(a, third['id'], 10);
      store.put(first);
      store.update(id, a, {'state': 'complete'});
      store.close();
      await store.open();
      expect(await names('favorites'), ['older.gif']);
      final top = await search({'category': 'recent', 'limit': 2});
      expect(_rows(top).map((e) => e['name']), ['older.gif', 'third.gif']);
      expect(_rows(top).first['lastUsed'], 50);
      final used = await search({
        'category': 'recent',
        'from': 50,
        'until': 51,
      });
      expect(_rows(used).single['name'], 'older.gif');
      expect(
        _rows(
          await search({'category': 'recent', 'cursor': top['cursor']}),
        ).single['name'],
        'new.gif',
      );
      await store.eraseMessage(a, b, id);
      expect(await names('favorites'), isEmpty);
      expect(await names('recent'), ['third.gif', 'new.gif']);
      expect(store.get(id, b)?['name'], 'other.gif');
      await store.eraseConversation(a, b);
      expect(await names('recent'), isEmpty);
    },
  );

  test(
    'desktop RPC locates previous history without reading it, resumes after the hit, and ignores hidden peers',
    () async {
      final rootShare = Directory(p.join(temp.path, 'Shared'));
      final desk = Desk(
        (op, args) async => switch (op) {
          'info' => {
            'platform': 'Windows',
            'name': 'test',
            'root': rootShare.path,
            'chatRoot': root.path,
          },
          'load' || 'save' => null,
          'open' => throw const FormatException('无法打开'),
          _ => throw UnsupportedError(op),
        },
        port: 0,
        testing: true,
      );
      await desk.start(activate: false);
      addTearDown(desk.stop);
      desk.trusted[a] = {'name': '配对设备'};
      final rows = [for (var i = 0; i < 202; i++) _message(a, '记录$i')];
      store.putBatch([...rows, _message(hidden, '隐藏')]);
      final target = rows[62];
      final args = {'device': a, 'id': target['id']};
      expect(_rows(await desk.call('chatSearch', {'query': '隐藏'})), isEmpty);
      expect(
        _rows(await desk.call('chatSearch', {'query': '记录62'})).single['peer'],
        a,
      );
      expect(
        (await desk.call('chatFavorite', {...args, 'value': true}))['favorite'],
        true,
      );
      final hit = await desk.call('chatLocate', args);
      expect(_rows(hit), hasLength(50));
      expect(_rows(hit).first['id'], rows[13]['id']);
      expect(_rows(hit).last['favorite'], true);
      expect(hit['older'], true);
      expect(hit['newer'], true);
      final page = await desk.call('chatList', {
        'device': a,
        'after': target['id'],
      });
      expect(_rows(page).first['text'], '记录63');
      expect(_rows(page).last['text'], '记录162');
      expect(page['newer'], true);
      expect(
        store.summaries().singleWhere((r) => r['peer'] == a)['unread'],
        202,
      );
      final file = _message(a, 'image.jpg', file: true);
      final fileArgs = {'device': a, 'id': file['id']};
      store.put(file);
      await expectLater(desk.call('chatUsed', fileArgs), throwsFormatException);
      await File(
        p.join(root.path, 'Files', a, file['id'], file['name']),
      ).create(recursive: true);
      await desk.call('chatPreview', {...fileArgs, 'record': false});
      await expectLater(desk.call('chatOpen', fileArgs), throwsFormatException);
      expect(await names('recent'), isEmpty);
      await desk.call('chatPreview', fileArgs);
      expect(await names('recent'), ['image.jpg']);
      desk.trusted.remove(a);
      expect(_rows(await desk.call('chatList', {'device': a})), isEmpty);
      await expectLater(desk.call('chatLocate', args), throwsFormatException);
      await expectLater(
        desk.call('chatSearch', {'device': a}),
        throwsFormatException,
      );
      expect(
        _rows(await desk.call('chatSearch', {'category': 'favorites'})),
        isEmpty,
      );
    },
  );
}
