import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:sync_everything/engine/chat_store.dart';
import 'package:sync_everything/engine/storage.dart';

import 'drop_fixture.dart';

const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';

class _Node extends DropNode {
  _Node(Directory sandbox, String platform)
    : chat = Directory(p.join(sandbox.path, platform, 'Chats')),
      super(Directory(p.join(sandbox.path, platform, 'Share')), platform);

  final Directory chat;
  final files = <String, List<int>>{};
  Json clip = {'kind': 'text', 'text': '继续编辑 🐬'};
  int reads = 0;
  bool failSave = false;

  @override
  Future<dynamic> native(String op, Json args) async {
    switch (op) {
      case 'info':
        return {...await super.native(op, args) as Json, 'chatRoot': chat.path};
      case 'paste':
      case 'import':
      case 'captureChat':
        final dir = Directory(args['dir']);
        expect(dir.parent.path, p.join(chat.path, 'Files', 'Import'));
        expect(p.basename(dir.path), matches(RegExp(r'^[0-9a-f]{64}$')));
        for (final file in files.entries) {
          await File(p.join(dir.path, file.key)).writeAsBytes(file.value);
        }
        return files.length;
      case 'clipboardRead':
        reads++;
        return clip;
      case 'thumbnail':
        expect(p.isWithin(chat.path, args['path']), isTrue);
        return args['metadata'] == true
            ? {'data': _png, 'durationMs': 3200}
            : _png;
      case 'save':
        if (failSave &&
            (args['data'] as String).contains('pendingChatImport')) {
          throw const FileSystemException('Simulated save failure');
        }
    }
    return super.native(op, args);
  }

  Future<Json> add(_Node peer, String source, [Json? more]) => desk.call(
    'chatDraftAdd',
    {'device': peer.id, 'source': source, ...?more},
  );

  Future<Json> send(_Node peer, List<Json> items, [String? text]) =>
      desk.call('chatDraftSend', {
        'device': peer.id,
        'tokens': [for (final item in items) item['token']],
        'text': text,
      });

  Future<List<Json>> list(_Node peer, {bool drafts = true}) async {
    final result = await desk.call(drafts ? 'chatDraftList' : 'chatList', {
      'device': peer.id,
    });
    return List<Json>.from(result[drafts ? 'items' : 'messages']);
  }

  File copy(_Node peer, Json item) =>
      File(p.join(chat.path, 'Files', peer.id, item['token'], item['name']));

  Directory get scratch => Directory(p.join(chat.path, 'Files', 'Import'));
}

void main() {
  late Directory sandbox;
  late _Node pc, phone;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('syncdesk-chat-draft-');
    pc = _Node(sandbox, 'Windows');
    phone = _Node(sandbox, 'Android');
    await Future.wait([pc.start(), phone.start()]);
    await pc.pair(phone);
  });

  tearDown(() async {
    await Future.wait([pc.desk.stop(), phone.desk.stop()]);
    final path = await sandbox.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), path) &&
        p.basename(path).startsWith('syncdesk-chat-draft-')) {
      await sandbox.delete(recursive: true);
    }
  });

  test(
    'text, image, video and captures remain private until confirmation',
    () async {
      expect(await pc.add(pc, 'paste'), {'text': '继续编辑 🐬'});
      expect((await pc.add(pc, 'capture'))['items'], isEmpty);
      pc.clip = {'kind': 'image', 'data': _png};
      final image = (await pc.add(pc, 'paste'))['items'].single as Json;
      expect(image['thumbnail'], base64Decode(_png));
      pc.files.addAll({
        '视频.mp4': [10, 20, 30, 40],
        '照片.jpg': [10, 20],
      });
      final media = List<Json>.from((await pc.add(pc, 'paste'))['items']);
      final video = media.singleWhere((e) => e['name'] == '视频.mp4');
      expect(video['durationMs'], 3200);
      expect(pc.reads, 2);
      pc.files
        ..clear()
        ..['截图.png'] = base64Decode(_png);
      final capture = (await pc.add(pc, 'capture'))['items'].single as Json;
      expect(await pc.list(pc), [image, ...media, capture]);
      expect(await pc.list(phone), isEmpty);
      expect(await pc.list(pc, drafts: false), isEmpty);
      expect(await pc.tasks(), isEmpty);
      expect(await pc.root.list().isEmpty, isTrue);
      expect(await pc.scratch.list().isEmpty, isTrue);
      final preview = await pc.desk.call('chatDraftPreview', {
        'device': pc.id,
        'token': video['token'],
      });
      expect(preview['url'], isNot(contains(video['token'])));
      final client = HttpClient();
      try {
        final request = await client.getUrl(Uri.parse(preview['url']));
        request.headers.set('range', 'bytes=1-2');
        final response = await request.close();
        expect(response.statusCode, 206);
        expect(await response.expand((chunk) => chunk).toList(), [20, 30]);
        await pc.desk.call('chatDraftRemove', {
          'device': pc.id,
          'token': video['token'],
        });
        expect(await pc.copy(pc, video).exists(), isFalse);
        final stale = await (await client.getUrl(
          Uri.parse(preview['url']),
        )).close();
        expect(stale.statusCode, 404);
        await stale.drain<void>();
      } finally {
        client.close(force: true);
      }
      final sent = await pc.send(pc, [capture, image], '截图说明 😀');
      expect(sent, {
        'count': 3,
        'sent': [capture['token'], image['token']],
        'textSent': true,
      });
      final rows = await pc.list(pc, drafts: false);
      expect(rows.map((row) => row['name'] ?? row['text']), [
        '截图.png',
        image['name'],
        '截图说明 😀',
      ]);
      expect((await pc.list(pc)).single['name'], '照片.jpg');
      await expectLater(
        pc.send(pc, [capture, image], '不要重复'),
        throwsFormatException,
      );
      expect(await pc.list(pc, drafts: false), hasLength(3));
    },
  );

  test(
    'offline upload retries one atomic ordered batch after storage failure',
    () async {
      await phone.desk.setActive(false);
      await pc.desk.check(phone.id);
      pc.files['视频.mp4'] = [1, 2, 3];
      final video = (await pc.add(phone, 'picker'))['items'].single as Json;
      final bytes = base64Decode(_png);
      final staging = pc.add(phone, 'bytes', {'name': '二.png', 'bytes': bytes});
      bytes[0] = 0;
      final image = (await staging)['items'].single as Json;
      expect(await pc.copy(phone, image).readAsBytes(), base64Decode(_png));
      await expectLater(pc.send(phone, [image, image]), throwsFormatException);
      await expectLater(pc.send(pc, [video]), throwsFormatException);
      await expectLater(
        pc.desk.call('chatDraftPreview', {
          'device': pc.id,
          'token': image['token'],
        }),
        throwsFormatException,
      );
      pc.failSave = true;
      await expectLater(
        pc.send(phone, [image, video], '延后送达'),
        throwsA(isA<FileSystemException>()),
      );
      pc.failSave = false;
      expect(await pc.tasks(), isEmpty);
      expect(await pc.list(phone, drafts: false), isEmpty);
      expect(await pc.list(phone), [video, image]);
      final sent = await pc.send(phone, [image, video], '延后送达');
      expect(sent['count'], 3);
      expect(await pc.list(phone), isEmpty);
      expect(await pc.tasks(), hasLength(2));
      await pc.desk.stop();
      await pc.start();
      await phone.desk.setActive(true);
      pc.desk.notice(phone.desk.hello, '127.0.0.1');
      phone.desk.notice(pc.desk.hello, '127.0.0.1');
      await Future.wait([pc.desk.check(phone.id), phone.desk.check(pc.id)]);
      await awaitDrop(() async {
        final rows = await phone.list(pc, drafts: false);
        return rows.length == 3 &&
            rows
                .where((row) => row['kind'] == 'file')
                .every((row) => row['state'] == 'complete');
      });
      final received = await phone.list(pc, drafts: false);
      expect(received.map((row) => row['name'] ?? row['text']), [
        '二.png',
        '视频.mp4',
        '延后送达',
      ]);
      expect(await phone.copy(pc, image).readAsBytes(), base64Decode(_png));
      expect(await phone.copy(pc, video).readAsBytes(), [1, 2, 3]);
    },
  );

  test(
    'unpair, cancellation and stale reservations clear only private copies',
    () async {
      phone.files['笔记.txt'] = [1, 2, 3];
      final local = (await phone.add(phone, 'picker'))['items'].single as Json;
      final remote = (await phone.add(pc, 'picker'))['items'].single as Json;
      await phone.desk.removeContact(pc.id, eraseChat: true);
      expect(await phone.copy(pc, remote).exists(), isFalse);
      expect(await phone.copy(phone, local).exists(), isTrue);
      await phone.desk.stop();
      expect(await phone.copy(phone, local).exists(), isFalse);

      final store = ChatStore(phone.chat);
      await store.open();
      final stale = {'name': '草稿.png', 'token': randomKey()};
      store.reserveDrafts(phone.id, {stale['token']!: stale['name']!});
      final orphan = phone.copy(phone, stale);
      await orphan.parent.create(recursive: true);
      await orphan.writeAsBytes([42]);
      final unrelated = File(p.join(orphan.parent.path, '保留.txt'));
      await unrelated.writeAsBytes([1]);
      store.close();
      await phone.start();
      expect(await orphan.exists(), isFalse);
      expect(await unrelated.exists(), isTrue);
      expect(await phone.list(phone), isEmpty);
    },
  );

  test(
    'restart recovers committed drafts before removing abandoned copies',
    () async {
      await pc.desk.setActive(false);
      phone.files['草图.png'] = base64Decode(_png);
      final image = (await phone.add(pc, 'paste'))['items'].single as Json;
      final db = sqlite3.open(p.join(phone.chat.path, 'messages.sqlite'));
      try {
        db.execute("""
        CREATE TRIGGER simulated_crash BEFORE INSERT ON messages
        WHEN new.kind='text' BEGIN SELECT raise(ABORT, 'disk full'); END
      """);
        final result = await phone.send(pc, [image], '保存后重试');
        expect(result['error'], isNotEmpty);
        expect(result['sent'], [image['token']]);
        expect(await phone.list(pc), isEmpty);
        expect(await phone.list(pc, drafts: false), isEmpty);
        expect(await phone.tasks(), hasLength(1));
        await expectLater(phone.send(pc, [image]), throwsFormatException);
      } finally {
        db.execute('DROP TRIGGER IF EXISTS simulated_crash');
        db.close();
      }
      await phone.desk.stop();
      await phone.start();
      expect(await phone.copy(pc, image).readAsBytes(), base64Decode(_png));
      final rows = await phone.list(pc, drafts: false);
      expect(rows.map((row) => row['name'] ?? row['text']), [
        '草图.png',
        '保存后重试',
      ]);
      expect(await phone.tasks(), hasLength(1));
    },
  );

  test('a failed or oversized append leaves earlier drafts intact', () async {
    pc.files['a.txt'] = [9];
    final first = (await pc.add(pc, 'picker'))['items'].single as Json;
    pc.files.clear();
    for (var i = 0; i < 40; i++) {
      pc.files['$i.txt'] = [i];
    }
    await expectLater(pc.add(pc, 'paste'), throwsFormatException);
    await expectLater(
      pc.add(pc, 'bytes', {'name': '../bad.png', 'bytes': base64Decode(_png)}),
      throwsFormatException,
    );
    expect(await pc.list(pc), [first]);
    expect(await pc.scratch.list().isEmpty, isTrue);
    await pc.copy(pc, first).writeAsString('changed');
    await expectLater(pc.send(pc, [first], '不应提前写入'), throwsFormatException);
    expect(await pc.list(pc, drafts: false), isEmpty);
    expect(await pc.list(pc), [first]);
  });
}
