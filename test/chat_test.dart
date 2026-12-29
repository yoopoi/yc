import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/mesh.dart';
import 'package:sync_everything/engine/storage.dart';

// Lose only the acknowledgement, after the other endpoint has processed
// a genuine authenticated POST. The retry must reuse the original ID.
class _Endpoint extends Desk {
  _Endpoint(super.native) : super(testing: true, port: 0);

  bool loseNextAck = false;
  bool failNextAck = false;
  Completer<void>? holdDownloads;
  bool loseReceipts = false;
  int fullInboxResponses = 0;
  final posts = <String>[];
  final downloads = <(String, String, String)>[];

  @override
  Future<Json> remote(String key, String op, [Json? args]) async {
    if (op == 'version') await holdDownloads?.future;
    if (op == 'receipt' && loseReceipts) {
      throw const SocketException('模拟断网');
    }
    final Json result;
    try {
      result = await super.remote(key, op, args);
    } on FormatException catch (e) {
      if (op == 'offer' && e.message == '对方有太多未处理的请求') {
        fullInboxResponses++;
      }
      rethrow;
    }
    if (op == 'chat') {
      posts.add(args!['id']);
      if (failNextAck) {
        failNextAck = false;
        throw const FormatException('模拟无法确认送达');
      }
      if (loseNextAck) {
        loseNextAck = false;
        throw const HttpException('模拟回执丢失');
      }
    }
    return result;
  }

  @override
  Future<void> servePeer(HttpRequest q, String key, bool writable) async {
    if (q.uri.path == '/file' && q.method == 'GET') {
      final id = q.headers.value('x-sync-chat');
      if (id != null) downloads.add((key, id, q.uri.queryParameters['path']!));
    }
    await super.servePeer(q, key, writable);
  }
}

class _Node {
  _Node(Directory sandbox, this.name)
    : shared = Directory(p.join(sandbox.path, name, 'share')),
      chatRoot = Directory(p.join(sandbox.path, name, 'chat'));

  final String name;
  final Directory shared, chatRoot;
  Directory? inbox;
  bool rejectShareCommit = false;
  final opened = <String>[];
  final pdfPaths = <String>[];
  final closedPdfs = <String>[];
  final cadPaths = <String>[];
  final tiles = <Json>[];
  Completer<void>? opening;
  final drops = <String, List<String>>{};
  Future<int> Function(Directory)? importer;
  String? saved;
  String? picked;
  late _Endpoint desk;
  String get id => desk.id;

  Future<void> start() async {
    await chatRoot.create(recursive: true);
    desk = _Endpoint((op, args) async {
      switch (op) {
        case 'info':
          return {
            'root': shared.path,
            'chatRoot': chatRoot.path,
            'sharedInboxRoot': ?inbox?.path,
            'platform': name == 'pc' ? 'Windows' : 'Android',
            'name': name,
          };
        case 'load':
          return saved;
        case 'save':
          if (rejectShareCommit &&
              args['data'].contains('"pendingChatImport"')) {
            throw const FileSystemException('模拟保存失败');
          }
          saved = args['data'];
          return null;
        case 'stats':
          return {'model': name};
        case 'pickRoot':
          return picked;
        case 'import':
          return importer!(Directory(args['dir']));
        case 'sharedInbox':
          final files = <Json>[];
          await for (final item in inbox!.list(recursive: true)) {
            if (item is File) {
              files.add({
                'path': item.path,
                'name': p.basename(item.path),
                'size': await item.length(),
                'dir': false,
              });
            }
          }
          return {'files': files, 'importing': false};
        case 'claimDrop':
          return drops.remove(args['token']);
        case 'pdfOpen':
          pdfPaths.add(args['path']);
          await opening?.future;
          return {'pages': 2};
        case 'pdfPage':
          return {'bytes': 'AQ==', 'width': args['width'], 'height': 720};
        case 'pdfClose':
          closedPdfs.add(args['session']);
          return null;
        case 'cadOpen':
          cadPaths.add(args['path']);
          return {'widthRatio': 0.9, 'heightRatio': 0.5, 'centerX': 0.6};
        case 'cadTile':
          tiles.add(args);
          return {'bytes': 'AQ=='};
        case 'cadClose':
          return null;
        case 'open':
          opened.add(args['path']);
          return null;
        default:
          throw UnsupportedError(op);
      }
    });
    await desk.start();
  }

  Future<void> restart() async {
    final identity = id;
    await desk.stop();
    await start();
    expect(id, identity);
  }

  Future<void> pair(_Node peer) async {
    desk.notice(peer.desk.hello, '127.0.0.1');
    await desk.pair(peer.id, peer.desk.issuePin(id));
    await Future.wait([desk.check(peer.id), peer.desk.check(id)]);
  }

  Future<void> reconnect(_Node peer) async {
    desk.notice(peer.desk.hello, '127.0.0.1');
    peer.desk.notice(desk.hello, '127.0.0.1');
    await _until('paired peers to reconnect', () async {
      await Future.wait([desk.check(peer.id), peer.desk.check(id)]);
      return desk.peers[peer.id]?['online'] == true &&
          peer.desk.peers[id]?['online'] == true;
    });
  }

  Future<Json?> latest(_Node peer) async {
    final list = List<Json>.from((await desk.call('state'))['chats']);
    return list.where((m) => m['peer'] == peer.id).firstOrNull;
  }

  Future<List<Json>> messages(_Node peer, {String? before}) async {
    final page = await desk.call('chatList', {
      'device': peer.id,
      'before': ?before,
    });
    return List<Json>.from(page['messages']);
  }

  Future<Json> send(_Node peer, String text) =>
      desk.call('chatSend', {'device': peer.id, 'text': text});

  Future<Json> sendFiles(_Node peer, List<Json> items) =>
      desk.call('chatSend', {'device': peer.id, 'items': items});

  Future<Json> answer(Json message, bool accept) =>
      desk.call('answer', {'offer': message['offer'], 'accept': accept});

  Future<Json> open(_Node peer, Json message) =>
      desk.call('chatOpen', {'device': peer.id, 'id': message['id']});

  File received(_Node peer, Json message) => File(
    p.join(chatRoot.path, 'Files', peer.id, message['id'], message['name']),
  );
}

Future<void> _until(String event, Future<bool> Function() ready) async {
  final watch = Stopwatch()..start();
  while (!await ready()) {
    if (watch.elapsed > const Duration(seconds: 12)) {
      fail('Timed out waiting for $event');
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
}

Json _fileOffer(Json row) => {
  'chat': true,
  'receipt': row['id'],
  'name': row['name'],
  'path': row['name'],
  'size': row['size'],
  'time': row['time'],
  'dir': false,
};

void main() {
  late Directory sandbox;
  late _Node a, b, c;
  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('syncdesk-chat-');
    a = _Node(sandbox, 'pc');
    b = _Node(sandbox, 'phone');
    c = _Node(sandbox, 'tablet');
    await Future.wait([a.start(), b.start(), c.start()]);
    await a.pair(b);
    await a.pair(c);
    await b.desk.call('autoReceive', {'device': a.id, 'enabled': false});
  });

  tearDown(() async {
    await Future.wait([a.desk.stop(), b.desk.stop(), c.desk.stop()]);
    final resolved = await sandbox.resolveSymbolicLinks();
    if (p.isWithin(
          await Directory.systemTemp.resolveSymbolicLinks(),
          resolved,
        ) &&
        p.basename(resolved).startsWith('syncdesk-chat-')) {
      await sandbox.delete(recursive: true);
    }
  });

  test(
    'local notes and picker files persist without a network or pairing',
    () async {
      final solo = _Node(sandbox, 'solo');
      await solo.start();
      try {
        expect(solo.desk.trusted, isEmpty);
        await solo.desk.setActive(false);
        final note = await solo.send(solo, '仅自己可见');
        final item = File(p.join(solo.shared.path, '临时.txt'));
        await item.writeAsString('原始内容');
        await solo.sendFiles(solo, await solo.desk.entries(solo.id, ''));
        await item.delete();
        solo.importer = (dir) async {
          await File(p.join(dir.path, '笔记.md')).writeAsString('# 随手记');
          return 1;
        };
        final saved = await solo.desk.call('chatImport', {'device': solo.id});
        expect(saved['count'], 1);
        await solo.restart();
        final rows = await solo.messages(solo);
        expect(rows.map((m) => m['state']), ['sent', 'complete', 'complete']);
        expect(
          rows.every((m) => m['read'] && m['mine'] && m['key'] == null),
          isTrue,
        );
        expect(rows.first['id'], note['id']);
        expect(rows.first['text'], '仅自己可见');
        expect((await solo.latest(solo))?['unread'], 0);
        expect(await solo.received(solo, rows[1]).readAsString(), '原始内容');
        await solo.open(solo, rows.last);
        expect(await File(solo.opened.single).readAsString(), '# 随手记');
        expect(await solo.desk.entries(solo.id, ''), isEmpty);
        expect((await solo.desk.snapshot())['tasks'], isEmpty);
        expect(solo.desk.posts, isEmpty);
        expect(solo.desk.trusted, isEmpty);
        await expectLater(
          solo.desk.call('chatRetry', {'device': solo.id, 'id': note['id']}),
          throwsFormatException,
        );
      } finally {
        await solo.desk.stop();
      }
    },
  );

  test(
    'private desktop drops stream locally but remain inaccessible to peers',
    () async {
      const token = '6fac4497-3a13-4070-b98e-2b10285e0423';
      final original = File(p.join(sandbox.path, '本地.jpg'));
      await original.writeAsBytes([255, 216, 255, 224, 0, 16]);
      a.drops[token] = [original.path];
      await a.desk.call('chatDrop', {'device': a.id, 'token': token});
      await original.delete();
      final row = (await a.messages(a)).single;
      final preview = await a.desk.call('chatPreview', {
        'device': a.id,
        'id': row['id'],
      });
      expect(preview['url'], isNot(contains(a.chatRoot.path)));
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final request = await client.getUrl(Uri.parse(preview['url']));
      request.headers.set('range', 'bytes=0-2');
      final response = await request.close();
      expect(response.statusCode, 206);
      expect(await response.expand((x) => x).toList(), [255, 216, 255]);
      await expectLater(
        b.desk.request(
          a.id,
          'file',
          path: row['name'],
          headers: {'x-sync-chat': row['id']},
        ),
        throwsFormatException,
      );
      expect(await b.desk.entries(a.id, ''), isEmpty);
      expect((await a.desk.snapshot())['tasks'], isEmpty);
      expect(await b.latest(a), isNull);
    },
  );

  test(
    'failed share commit keeps the source available for a local-only retry',
    () async {
      b.inbox = await Directory(p.join(sandbox.path, 'inbox')).create();
      await b.restart();
      const ref = 'e3a73aa0-01e1-4d31-9320-000000000002';
      final input = await File(
        p.join(b.inbox!.path, ref, '重试.txt'),
      ).create(recursive: true);
      await input.writeAsString('保存失败后重试');
      b.rejectShareCommit = true;
      await expectLater(
        b.desk.call('sendShared', {
          'devices': [b.id, a.id],
          'paths': [ref],
        }),
        throwsA(isA<FileSystemException>()),
      );
      b.rejectShareCommit = false;
      expect(await input.exists(), isTrue);
      expect((await b.desk.snapshot())['sharedFiles'], hasLength(1));
      expect((await b.desk.snapshot())['tasks'], isEmpty);
      expect(await b.messages(a), isEmpty);
      expect(await b.messages(b), isEmpty);
      final result = await b.desk.call('sendShared', {
        'devices': [b.id],
        'paths': [ref],
      });
      expect(result['count'], 1);
      expect(result['saved'], 1);
      await b.restart();
      final row = (await b.messages(b)).single;
      expect(await b.received(b, row).readAsString(), '保存失败后重试');
      expect(await input.exists(), isFalse);
      expect((await b.desk.snapshot())['tasks'], isEmpty);
      expect(await b.messages(a), isEmpty);
    },
  );

  test(
    'system share saves once locally and delivers to an offline chat after restart',
    () async {
      b.inbox = await Directory(p.join(sandbox.path, 'inbox')).create();
      await b.restart();
      await b.reconnect(a);
      await a.desk.setActive(false);
      await b.desk.check(a.id);
      const ref = 'e3a73aa0-01e1-4d31-9320-000000000001';
      final input = await File(
        p.join(b.inbox!.path, ref, '附件.txt'),
      ).create(recursive: true);
      await input.writeAsString('系统分享');
      final args = {
        'devices': [b.id, a.id, b.id],
        'paths': [ref],
      };
      await expectLater(
        b.desk.call('sendShared', {
          ...args,
          'devices': [b.id, c.id],
        }),
        throwsFormatException,
      );
      expect(await b.messages(b), isEmpty);
      final result = await b.desk.call('sendShared', args);
      expect(result['count'], 2);
      expect(result['saved'], 1);
      expect(await input.exists(), isFalse);
      expect((await b.desk.snapshot())['tasks'], hasLength(1));
      await b.restart();
      final local = (await b.messages(b)).single;
      final outgoing = (await b.messages(a)).single;
      expect(local['state'], 'complete');
      expect(outgoing['state'], anyOf('waiting', 'reconnecting'));
      expect(local['id'], isNot(outgoing['id']));
      await b.open(b, local);
      await b.open(a, outgoing);
      expect(b.opened.first, b.opened.last);
      expect(await File(b.opened.first).readAsString(), '系统分享');
      expect(await b.desk.entries(b.id, ''), isEmpty);
      await a.desk.setActive(true);
      await b.reconnect(a);
      await _until(
        'delivery to remote chat',
        () async =>
            (await b.latest(a))?['state'] == 'complete' &&
            (await a.latest(b))?['state'] == 'complete',
      );
      final incoming = (await a.messages(b)).single;
      expect(incoming['id'], outgoing['id']);
      expect(await a.received(b, incoming).readAsString(), '系统分享');
      expect((await b.messages(b)).single['id'], local['id']);
      expect(await a.messages(a), isEmpty);
      expect((await b.desk.snapshot())['sharedFiles'], isEmpty);
    },
  );

  test(
    'desktop chat drop is scoped, automatic and viewable offline by range',
    () async {
      const token = '6fac4497-3a13-4070-b98e-2b10285e0423';
      final image = File(p.join(sandbox.path, '旅游.JPG'));
      final doc = File(p.join(sandbox.path, '描述.md'));
      await image.writeAsBytes([255, 216, 255, 224, 0, 16]);
      await doc.writeAsString('测试');
      a.drops[token] = [image.path, doc.path];
      final args = {'device': c.id, 'token': token};
      expect((await a.desk.call('chatDrop', args))['count'], 2);
      await expectLater(a.desk.call('chatDrop', args), throwsFormatException);
      await _until('two automatic attachments', () async {
        final rows = await c.messages(a);
        return rows.length == 2 && rows.every((m) => m['state'] == 'complete');
      });
      final row = (await c.messages(
        a,
      )).firstWhere((m) => m['name'] == '旅游.JPG');
      expect((await c.desk.snapshot())['offers'], isEmpty);
      await expectLater(
        c.desk.call('chatPreview', {'device': b.id, 'id': row['id']}),
        throwsFormatException,
      );
      await a.desk.setActive(false);
      final result = await c.desk.call('chatPreview', {
        'device': a.id,
        'id': row['id'],
      });
      expect(result['name'], '旅游.JPG');
      expect(result['url'], isNot(contains(c.chatRoot.path)));
      expect(c.opened, isEmpty);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final request = await client.getUrl(Uri.parse(result['url']));
      request.headers.set('range', 'bytes=0-2');
      final res = await request.close();
      expect(res.statusCode, 206);
      expect(res.headers.contentType?.mimeType, 'image/jpeg');
      expect(await res.expand((x) => x).toList(), [255, 216, 255]);
      expect(await c.desk.entries(c.id, ''), isEmpty);
    },
  );

  test('PDF uses only scoped local and offline chat files', () async {
    final file = File(p.join(a.shared.path, '课件 #1.PDF'));
    await file.writeAsString('%PDF-1.4');
    final item = (await a.desk.entries(a.id, '')).single;
    final local = await a.desk.call('preview', {...item, 'device': a.id});
    final session = await a.desk.call('pdfOpen', local);
    expect(a.pdfPaths.single, await file.resolveSymbolicLinks());
    expect(session['pages'], 2);
    final args = {'session': session['session'], 'page': 1, 'width': 960};
    expect((await a.desk.call('pdfPage', args))['width'], 960);
    for (final bad in [
      {'page': 2},
      {'page': -1},
      {'width': 48000},
      {'width': 0},
    ]) {
      await expectLater(
        a.desk.call('pdfPage', {...args, ...bad}),
        throwsFormatException,
      );
    }
    await a.desk.call('pdfClose', session);
    await expectLater(a.desk.call('pdfPage', args), throwsFormatException);
    for (final url in [
      file.path,
      'https://example.invalid/file.pdf',
      (local['url'] as String).replaceFirst('127.0.0.1', '192.168.0.1'),
      a.desk.link(a.id, '../sensitive.pdf'),
      a.desk.link(a.id, 'fake.md'),
    ]) {
      await expectLater(
        a.desk.call('pdfOpen', {'url': url}),
        throwsFormatException,
      );
    }
    expect(a.pdfPaths, hasLength(1));
    await a.sendFiles(c, [item]);
    await _until(
      'saved PDF',
      () async => (await c.latest(a))?['state'] == 'complete',
    );
    final row = (await c.messages(a)).single;
    await a.desk.setActive(false);
    final url = await c.desk.call('chatPreview', {
      'device': a.id,
      'id': row['id'],
    });
    final chat = await c.desk.call('pdfOpen', url);
    final copy = c.received(a, row);
    expect(c.pdfPaths.single, await copy.resolveSymbolicLinks());
    await c.desk.call('pdfClose', chat);
    expect(await copy.exists(), isTrue);
    expect(c.opened, isEmpty);
  });

  test(
    'remote PDF is privately staged and released even after early exit',
    () async {
      final file = File(p.join(c.shared.path, '项目.pdf'));
      await file.writeAsString('%PDF-1.4');
      final url = a.desk.link(c.id, '项目.pdf');
      final first = await a.desk.call('pdfOpen', {'url': url, 'request': '1'});
      final cached = File(a.pdfPaths.single);
      expect(await cached.readAsString(), '%PDF-1.4');
      expect(await a.desk.entries(a.id, ''), isEmpty);
      final second = await a.desk.call('pdfOpen', {'url': url, 'request': '2'});
      expect(await cached.exists(), isFalse);
      await a.desk.call('pdfClose', first);
      await a.desk.call('pdfClose', {'request': '1'});
      expect(await File(a.pdfPaths.last).exists(), isTrue);
      await a.desk.call('pdfClose', second);
      expect(await File(a.pdfPaths.last).exists(), isFalse);
      a.opening = Completer<void>();
      final pending = a.desk.call('pdfOpen', {'url': url, 'request': '3'});
      await _until('opening', () async => a.pdfPaths.length == 3);
      expect(await a.desk.call('viewerProgress', {'request': '2'}), isEmpty);
      expect(await a.desk.call('viewerProgress', {'request': '3'}), {
        'received': 8,
        'total': 8,
      });
      await a.desk.call('pdfClose', {'request': '3'});
      expect(await a.desk.call('viewerProgress', {'request': '3'}), isEmpty);
      a.opening!.complete();
      await expectLater(pending, throwsFormatException);
      expect(await File(a.pdfPaths.last).exists(), isFalse);
      expect(await file.exists(), isTrue);
    },
  );

  test(
    'CAD reading uses scoped tickets, bounded tile coordinates and independent close tokens',
    () async {
      final dwg = File(p.join(c.shared.path, '厂房.DWG'));
      await dwg.writeAsString('AC1032');
      final url = a.desk.link(c.id, '厂房.DWG');
      await expectLater(
        a.desk.call('pdfOpen', {'url': url}),
        throwsFormatException,
      );
      final doc = await a.desk.call('cadOpen', {'url': url});
      final local = File(a.cadPaths.single);
      expect(local.path, endsWith('.dwg'));
      expect(await local.readAsString(), 'AC1032');
      expect(doc['widthRatio'], .9);
      expect(doc['centerX'], .6);
      expect(doc['centerY'], .5);
      expect(doc.containsKey('path'), isFalse);
      final tile = {'session': doc['session'], 'level': 1, 'x': 1, 'y': 0};
      for (final bad in [
        {'level': 24},
        {'x': -1},
        {'y': 2},
        {'level': 0},
        {'session': 'other'},
      ]) {
        await expectLater(
          a.desk.call('cadTile', {...tile, ...bad}),
          throwsFormatException,
        );
      }
      expect(a.tiles, isEmpty);
      await a.desk.call('pdfClose', doc);
      await a.desk.call('cadTile', tile);
      expect(a.tiles.single, tile);
      await a.desk.call('cadClose', doc);
      expect(await local.exists(), isFalse);
      await expectLater(a.desk.call('cadTile', tile), throwsFormatException);
    },
  );

  test(
    'DXF over 8 MiB sends, auto-saves and opens from offline chat',
    () async {
      final file = File(p.join(sandbox.path, '图纸.DXF'));
      await file.writeAsString('999\n${"X" * 192}\n' * 46000 + '0\nEOF\n');
      const token = '6fac4497-3a13-4070-b98e-2b10285e0423';
      a.drops[token] = [file.path];
      await a.desk.call('chatDrop', {'device': c.id, 'token': token});
      await _until(
        'DXF attachment',
        () async => (await c.latest(a))?['state'] == 'complete',
      );
      await a.desk.setActive(false);
      final row = (await c.messages(a)).single;
      final url = await c.desk.call('chatPreview', {
        'device': a.id,
        'id': row['id'],
      });
      final doc = await c.desk.call('cadOpen', url);
      expect(url['size'], greaterThan(8 << 20));
      expect(url['size'], await file.length());
      expect(
        c.cadPaths.single,
        await c.received(a, row).resolveSymbolicLinks(),
      );
      await c.desk.call('cadClose', doc);
      expect(await c.received(a, row).exists(), isTrue);
      expect(c.opened, isEmpty);
    },
  );

  test('chat drops validate every path before sending any file', () async {
    const token = '6fac4497-3a13-4070-b98e-2b10285e0423';
    final image = File(p.join(sandbox.path, 'outside.jpg'));
    await image.writeAsString('example');
    for (final invalid in [
      a.shared.path,
      p.join(a.chatRoot.path, 'messages.sqlite'),
    ]) {
      a.drops[token] = [image.path, invalid];
      await expectLater(
        a.desk.call('chatDrop', {'device': c.id, 'token': token}),
        throwsFormatException,
      );
      expect(await a.messages(c), isEmpty);
    }
  });

  test(
    'Unicode round trips and opening one conversation only clears its own unread count',
    () async {
      const text = '你好 👩🏽‍💻 👨‍👩‍👧‍👦\nالعربية עברית e\u0301 “原样保留”';
      expect(
        (await a.desk.call('state'))['chatRoot'],
        await a.chatRoot.resolveSymbolicLinks(),
      );
      await b.send(a, text);
      await c.send(a, '独立会话');
      await _until(
        'two independent unread conversations',
        () async =>
            (await a.latest(b))?['unread'] == 1 &&
            (await a.latest(c))?['unread'] == 1,
      );
      final received = (await a.messages(b)).single;
      expect(received['text'], text);
      expect(received['kind'], 'text');
      expect(received['state'], 'received');
      expect(received['mine'], isFalse);
      expect(received['peer'], b.id);
      expect(received['at'], isA<int>());
      expect(validId(received['id']), isTrue);
      expect((await a.latest(b))?['unread'], 0);
      expect((await a.latest(c))?['unread'], 1);
      await _until(
        'sender receipt',
        () async => (await b.latest(a))?['state'] == 'sent',
      );
      final sent = (await b.messages(a)).single;
      expect(sent['id'], received['id']);
      expect(sent['mine'], isTrue);
      expect(sent['peer'], a.id);
      expect(sent['text'], text);
      expect((await b.latest(a))?['unread'], 0);
      await a.send(b, '收到 ✅');
      await _until('reply', () async => (await b.latest(a))?['unread'] == 1);
      expect((await b.messages(a)).map((m) => m['text']), [text, '收到 ✅']);
      expect((await c.messages(a)).single['text'], '独立会话');
    },
  );

  test(
    'chatRetry reuses a failed text ID and never duplicates a delivered message',
    () async {
      a.desk.failNextAck = true;
      final token = (await a.send(b, '请确认接收'))['id'];
      Future<Json> retry(_Node sender, _Node receiver) =>
          sender.desk.call('chatRetry', {'device': receiver.id, 'id': token});
      await _until(
        'unconfirmed outgoing text',
        () async => (await a.latest(b))?['state'] == 'error',
      );
      expect((await b.latest(a))?['unread'], 1);
      await expectLater(retry(b, a), throwsFormatException);
      await expectLater(retry(a, c), throwsFormatException);
      expect((await retry(a, b))['id'], token);
      await _until(
        'confirmed retry',
        () async => (await a.latest(b))?['state'] == 'sent',
      );
      expect(a.desk.posts, [token, token]);
      expect((await b.latest(a))?['unread'], 1);
      expect((await a.messages(b)).single['id'], token);
      expect((await b.messages(a)).single['id'], token);
      expect(await c.messages(a), isEmpty);
      await expectLater(retry(a, b), throwsFormatException);
    },
  );

  test(
    'the private message store cannot be shared or read through another paired device',
    () async {
      const privateText = '仅属于手机与电脑的对话';
      await b.send(a, privateText);
      await _until(
        'a private message',
        () async => (await a.latest(b))?['text'] == privateText,
      );
      final publicStatus = await c.desk.remote(a.id, 'status');
      expect(publicStatus, isNot(contains('chats')));
      expect(publicStatus, isNot(contains('chatRoot')));
      expect(publicStatus.toString(), isNot(contains(privateText)));
      await expectLater(c.desk.request(a.id, 'chat'), throwsFormatException);
      final privateSubfolder = await Directory(
        p.join(a.chatRoot.path, 'Files'),
      ).create(recursive: true);
      for (final unsafe in [
        a.chatRoot.parent.path,
        a.chatRoot.path,
        privateSubfolder.path,
      ]) {
        a.picked = unsafe;
        await expectLater(a.desk.call('root'), throwsFormatException);
        expect(p.equals(a.desk.share.root.path, a.shared.path), isTrue);
      }
      expect(await c.desk.entries(a.id, ''), isEmpty);
      expect((await a.messages(b)).single['text'], privateText);
    },
  );

  test(
    'message IDs are scoped to the authenticated sender and payload metadata cannot impersonate a peer',
    () async {
      final token = randomKey();
      final text = '文' * 8000;
      await b.desk.remote(a.id, 'chat', {'id': token, 'text': text});
      await c.desk.remote(a.id, 'chat', {
        'id': token,
        'text': '同编号，不同设备',
        'peer': b.id,
        'from': b.id,
        'mine': true,
        'read': true,
      });
      await b.desk.remote(a.id, 'chat', {'id': token, 'text': '重复提交'});
      expect((await a.latest(b))?['unread'], 1);
      expect((await a.latest(c))?['unread'], 1);
      expect((await a.messages(b)).single['text'], text);
      final separate = (await a.messages(c)).single;
      expect(separate['id'], token);
      expect(separate['peer'], c.id);
      expect(separate['mine'], isFalse);
      expect(separate['text'], '同编号，不同设备');
    },
  );

  test(
    'a lost acknowledgement retries the same ID without duplicating the message or unread count',
    () async {
      a.desk.loseNextAck = true;
      await a.send(b, '只显示一次');
      await _until(
        'retry after lost receipt',
        () async =>
            a.desk.posts.length >= 2 && (await a.latest(b))?['state'] == 'sent',
      );
      final id = a.desk.posts.first;
      expect(a.desk.posts.toSet(), {id});
      expect((await b.latest(a))?['unread'], 1);
      expect((await b.messages(a)).single['id'], id);
      await b.restart();
      await b.reconnect(a);
      await a.desk.remote(b.id, 'chat', {'id': id, 'text': '只显示一次'});
      expect((await b.latest(a))?['unread'], 0);
      expect((await b.messages(a)).single['text'], '只显示一次');
    },
  );

  test(
    'outbox survives a sender restart offline, history and read state survive receiver restarts',
    () async {
      await b.desk.setActive(false);
      await a.desk.check(b.id);
      expect(a.desk.peers[b.id]?['online'], isFalse);
      await a.send(b, '等你上线再发 🛰️');
      final pending = (await a.latest(b))!;
      expect(pending['state'], anyOf('sending', 'reconnecting', 'waiting'));
      await a.restart();
      expect((await a.latest(b))?['id'], pending['id']);
      await b.desk.setActive(true);
      await b.reconnect(a);
      await _until(
        'offline delivery',
        () async =>
            (await b.latest(a))?['unread'] == 1 &&
            (await a.latest(b))?['state'] == 'sent',
      );
      await b.restart();
      expect((await b.latest(a))?['unread'], 1);
      final stored = (await b.messages(a)).single;
      expect(stored['id'], pending['id']);
      expect(stored['text'], '等你上线再发 🛰️');
      await b.restart();
      expect((await b.latest(a))?['unread'], 0);
      expect((await b.messages(a)).single['id'], stored['id']);
      expect(await c.latest(a), isNull);
    },
  );

  test(
    '100-message pagination is chronological and exclusive, malformed and unpaired submissions are rejected',
    () async {
      await expectLater(b.send(c, '还没配对'), throwsFormatException);
      await expectLater(a.send(b, 'x' * 8001), throwsFormatException);
      await expectLater(a.send(b, '   \n\t'), throwsFormatException);
      await expectLater(
        a.desk.remote(b.id, 'chat', {'id': 'invalid', 'text': '无效'}),
        throwsFormatException,
      );
      await expectLater(
        a.desk.remote(b.id, 'chat', {'id': randomKey(), 'text': 'x' * 8001}),
        throwsFormatException,
      );
      for (int i = 0; i < 103; i++) {
        await a.desk.remote(b.id, 'chat', {'id': randomKey(), 'text': '消息 $i'});
      }
      expect((await b.latest(a))?['unread'], 103);
      final newest = await b.messages(a);
      expect(newest, hasLength(100));
      final oldest = await b.messages(a, before: newest.first['id']);
      expect(oldest, hasLength(3));
      final all = [...oldest, ...newest];
      expect(all.map((m) => m['id']).toSet(), hasLength(103));
      expect(all.map((m) => m['text']), List.generate(103, (i) => '消息 $i'));
      for (int i = 1; i < all.length; i++) {
        expect(all[i]['at'], greaterThanOrEqualTo(all[i - 1]['at']));
      }
    },
  );

  test(
    'queued chat copies survive a long outage before the first byte',
    () async {
      for (var i = 0; i < 5; i++) {
        await File(p.join(a.shared.path, '$i.txt')).writeAsString('第 $i 个');
      }
      final gate = c.desk.holdDownloads = Completer<void>();
      c.desk.loseReceipts = true;
      try {
        await a.sendFiles(c, await a.desk.entries(a.id, ''));
        final tasks = a.desk.settings['transfers'] as List;
        await _until(
          'all five offers acknowledged',
          () async =>
              tasks.length == 5 && tasks.every((t) => t['sent'] == true),
        );
        final incoming = (await c.desk.snapshot())['tasks'] as List;
        expect(incoming.where((t) => t['state'] == 'waiting'), hasLength(2));
        await a.desk.setActive(false);
        for (final t in tasks) {
          t['sentAt'] = now - const Duration(minutes: 11).inMilliseconds;
        }
        await a.restart();
        expect(
          (await a.messages(c)).where((m) => m['state'] == 'error'),
          isEmpty,
        );
        await a.reconnect(c);
      } finally {
        c.desk.loseReceipts = false;
        gate.complete();
      }
      await _until(
        'five complete chat attachments',
        () async =>
            (await a.messages(c)).every((m) => m['state'] == 'complete'),
      );
      expect(a.desk.downloads, hasLength(5));
      expect((await c.messages(a)).map((m) => m['id']).toSet(), hasLength(5));
    },
  );

  test(
    'a full manual inbox queues the next batch without granting it',
    () async {
      for (var i = 0; i < 42; i++) {
        await File(p.join(a.shared.path, '$i.dat')).writeAsString('附件 $i');
      }
      final files = await a.desk.entries(a.id, '');
      await a.sendFiles(b, files.take(40).toList());
      await _until(
        '40 manual offers',
        () async => (await b.messages(a)).length == 40,
      );
      final first = await b.messages(a);
      final next = files.skip(40).toList();
      await a.sendFiles(b, next);
      await _until(
        'the full inbox response',
        () async => a.desk.fullInboxResponses > 0,
      );
      expect((await b.desk.snapshot())['offers'], hasLength(40));
      expect(
        (await a.messages(b)).where((m) => m['state'] == 'error'),
        isEmpty,
      );
      expect(a.desk.downloads, isEmpty);

      await b.answer(first[0], false);
      await _until(
        'one invitation replaces the declined one',
        () async => (await b.messages(a)).length == 41,
      );
      expect((await b.messages(a)).last['name'], next.first['name']);
      expect((await b.desk.snapshot())['offers'], hasLength(40));
      expect(a.desk.downloads, isEmpty);

      await b.answer(first[1], true);
      await _until(
        'the last invitation and only one approved download',
        () async {
          final rows = await b.messages(a);
          return rows.length == 42 && rows[1]['state'] == 'complete';
        },
      );
      final received = await b.messages(a);
      expect(received.where((m) => m['offer'] != null), hasLength(40));
      expect(received.map((m) => m['id']).toSet(), hasLength(42));
      expect(received.last['name'], next.last['name']);
      expect(a.desk.downloads.single.$3, first[1]['name']);
      expect(
        (await a.messages(b)).where((m) => m['state'] == 'error'),
        isEmpty,
      );
    },
  );

  test('manual approval during an outage survives invitation expiry', () async {
    for (final name in ['同意', '过期']) {
      await File(p.join(a.shared.path, name)).writeAsString(name);
    }
    final gate = b.desk.holdDownloads = Completer<void>();
    b.desk.loseReceipts = true;
    try {
      await a.sendFiles(b, await a.desk.entries(a.id, ''));
      final tasks = a.desk.settings['transfers'] as List;
      await _until(
        'two manual offers acknowledged',
        () async => tasks.length == 2 && tasks.every((t) => t['sent'] == true),
      );
      final pending = await b.messages(a);
      await a.desk.setActive(false);
      await b.answer(pending.singleWhere((m) => m['name'] == '同意'), true);
      final before = now - const Duration(minutes: 11).inMilliseconds;
      b.desk.settings['offers'].single['at'] = before;
      for (final task in tasks) {
        task['sentAt'] = before;
      }
      await a.restart();
      await a.reconnect(b);
      await _until('approval status after reconnect', () async {
        final rows = await a.messages(b);
        return rows.singleWhere((m) => m['name'] == '同意')['state'] ==
                'running' &&
            rows.singleWhere((m) => m['name'] == '过期')['state'] == 'error';
      });
      expect((await b.desk.snapshot())['offers'], isEmpty);
      expect(await b.messages(a), hasLength(2));
    } finally {
      b.desk.loseReceipts = false;
      gate.complete();
    }
    await _until(
      'only the approved attachment completes',
      () async => (await a.messages(b)).any((m) => m['state'] == 'complete'),
    );
    expect(a.desk.downloads.single.$3, '同意');
  });

  test('a replay repairs an interrupted inbox commit exactly once', () async {
    const name = '重试.txt';
    await File(p.join(a.shared.path, name)).writeAsString('原始内容');
    await a.sendFiles(b, await a.desk.entries(a.id, ''));
    await _until('manual offer', () async => (await b.messages(a)).isNotEmpty);
    final row = (await b.messages(a)).single;
    final offer = _fileOffer(row);

    // Keep SQLite intact and restore the settings snapshot from just before
    // the offer was persisted, as would happen after a process kill.
    await b.desk.stop();
    final saved = jsonDecode(b.saved!) as Json;
    saved['offers'] = [];
    b.saved = jsonEncode(saved);
    await b.start();
    await b.reconnect(a);
    await b.desk.call('autoReceive', {'device': a.id, 'enabled': true});
    expect((await b.messages(a)).single['offer'], isNull);
    await expectLater(
      a.desk.remote(b.id, 'offer', {...offer, 'size': 0}),
      throwsFormatException,
    );
    await Future.wait([
      a.desk.remote(b.id, 'offer', offer),
      a.desk.remote(b.id, 'offer', offer),
    ]);
    await _until(
      'orphan repaired',
      () async =>
          (await b.messages(a)).single['state'] == 'complete' &&
          (await a.messages(b)).single['state'] == 'complete',
    );
    await b.desk.call('clearTasks');
    final response = await a.desk.remote(b.id, 'offer', offer);
    expect(response['state'], 'complete');
    expect((await b.desk.snapshot())['tasks'], isEmpty);
    expect(a.desk.downloads, hasLength(1));
    expect(await b.received(a, row).readAsString(), '原始内容');
  });

  test('a repeated offer cannot alter metadata or reverse direction', () async {
    const name = '文件.dat';
    await File(p.join(a.shared.path, name)).writeAsString('保留');
    await a.sendFiles(b, await a.desk.entries(a.id, ''));
    await _until('pending offer', () async => (await b.messages(a)).isNotEmpty);
    final row = (await b.messages(a)).single;
    final offer = _fileOffer(row);
    for (final patch in [
      {'name': '修改.dat', 'path': '修改.dat'},
      {'size': 0},
      {'time': 0},
      {'chat': false},
    ]) {
      await expectLater(
        a.desk.remote(b.id, 'offer', {...offer, ...patch}),
        throwsFormatException,
      );
    }
    await expectLater(
      b.desk.remote(a.id, 'offer', offer),
      throwsFormatException,
    );
    final foreign = await c.desk.remote(a.id, 'offer', {
      ...offer,
      'checkOnly': true,
    });
    expect(foreign['state'], 'error');
    expect(await a.messages(c), isEmpty);
    expect((await b.messages(a)).single['offer'], row['offer']);
    expect((await a.messages(b)).single['mine'], isTrue);
    expect(await a.received(b, row).readAsString(), '保留');
  });

  test(
    'only the intended peer can download chat attachments and the receiver explicitly accepts each one',
    () async {
      final source = await Directory(p.join(a.shared.path, '测试目录')).create();
      final binary = File(p.join(source.path, '数据.bin'));
      final notes = File(p.join(source.path, '随手记 📝.md'));
      await binary.writeAsBytes(
        List<int>.generate(512 * 1024 + 17, (i) => (i * 11 + i ~/ 917) % 256),
      );
      await notes.writeAsString('# 附件\n中文与 emoji 🌐');
      final checks = {
        for (final file in [binary, notes])
          p.basename(file.path): await fileSha256(file.path),
      };
      final folder = (await a.desk.entries(a.id, '')).single;
      await expectLater(a.sendFiles(b, [folder]), throwsFormatException);
      final items = await a.desk.entries(a.id, folder['path']);
      await a.sendFiles(b, items);
      // The outgoing snapshot is private. Remove the two original shared files
      // immediately, before the receiver has had a chance to accept anything.
      await binary.delete();
      await notes.delete();
      expect(await c.desk.entries(a.id, folder['path']), isEmpty);
      await _until(
        'two offers',
        () async => (await b.latest(a))?['unread'] == 2,
      );
      final incoming = await b.messages(a);
      final outgoing = await a.messages(b);
      expect(incoming, hasLength(2));
      expect(incoming.map((m) => m['name']).toSet(), checks.keys.toSet());
      expect(outgoing, hasLength(2));
      expect(a.desk.trusted[b.id]['write'], isFalse);
      expect(b.desk.trusted[a.id]['write'], isFalse);
      expect(await c.latest(a), isNull);
      for (final file in incoming) {
        final id = file['id'] as String, name = file['name'] as String;
        expect(validId(id), isTrue);
        expect(file['kind'], 'file');
        expect(file['offer'], isNotNull);
        expect(file['mine'], isFalse);
        final sender = outgoing.singleWhere((m) => m['id'] == id);
        expect(sender['mine'], isTrue);
        expect(sender['key'], id);
        expect(sender['name'], name);
        expect(await fileSha256(a.received(b, sender).path), checks[name]);
        expect(await b.received(a, file).exists(), isFalse);
        await expectLater(b.open(a, file), throwsFormatException);
        // C really is paired with A and knows the exact filename and message ID.
        // It still cannot use B's attachment capability, nor fake B's receipt.
        await expectLater(
          c.desk.request(
            a.id,
            'file',
            path: name,
            headers: {'x-sync-chat': id},
          ),
          throwsFormatException,
        );
        await expectLater(
          c.desk.remote(a.id, 'receipt', {
            'key': id,
            'state': 'complete',
            'done': file['size'],
            'total': file['size'],
          }),
          throwsFormatException,
        );
        await expectLater(
          b.desk.request(
            a.id,
            'file',
            path: 'other.bin',
            headers: {'x-sync-chat': id},
          ),
          throwsFormatException,
        );
        await b.answer(file, true);
      }
      await _until(
        'both files and receipts',
        () async =>
            (await b.messages(a)).every((m) => m['state'] == 'complete') &&
            (await a.messages(b)).every((m) => m['state'] == 'complete'),
      );
      expect(await b.desk.entries(b.id, ''), isEmpty);
      expect(await c.desk.entries(c.id, ''), isEmpty);
      expect(b.opened, isEmpty);
      await b.restart();
      final persisted = await b.messages(a);
      expect(persisted, hasLength(2));
      for (final message in persisted) {
        final destination = b.received(a, message);
        expect(message['state'], 'complete');
        expect(await fileSha256(destination.path), checks[message['name']]);
        expect(
          a.desk.downloads,
          contains((b.id, message['id'], message['name'])),
        );
        await expectLater(b.open(c, message), throwsFormatException);
        await b.open(a, message);
        expect(p.equals(b.opened.last, destination.path), isTrue);
      }
      expect(b.opened, hasLength(2));
    },
  );

  test(
    'native chat import stages privately, leaves one outgoing copy, and delivers it after acceptance',
    () async {
      const name = '相册 🌱.jpg';
      final original = File(p.join(sandbox.path, name));
      await original.writeAsBytes(List<int>.generate(127133, (i) => i % 251));
      final checksum = await fileSha256(original.path);
      final staging = <Directory>[];
      final files = Directory(p.join(a.chatRoot.path, 'Files'));
      a.importer = (temp) async {
        final path = await temp.resolveSymbolicLinks();
        final private = await files.resolveSymbolicLinks();
        final shared = await a.shared.resolveSymbolicLinks();
        expect(p.isAbsolute(temp.path), isTrue);
        expect(p.isWithin(private, path), isTrue);
        expect(p.isWithin(shared, path), isFalse);
        expect(await temp.list().isEmpty, isTrue);
        staging.add(temp);
        await original.copy(p.join(path, name));
        expect(await c.desk.entries(a.id, ''), isEmpty);
        if (staging.length > 1) throw const FormatException('模拟系统选择器中断');
        return 1;
      };
      final result = await a.desk.call('chatImport', {'device': b.id});
      expect(result['count'], 1);
      expect(await staging.single.exists(), isFalse);
      final sent = (await a.messages(b)).single;
      expect(sent['name'], name);
      final copy = a.received(b, sent);
      expect(await fileSha256(copy.path), checksum);
      await _until(
        'private import offer',
        () async => (await b.latest(a))?['unread'] == 1,
      );
      final incoming = (await b.messages(a)).single;
      expect(await b.received(a, incoming).exists(), isFalse);
      await b.answer(incoming, true);
      await _until(
        'import delivery',
        () async =>
            (await b.latest(a))?['state'] == 'complete' &&
            (await a.latest(b))?['state'] == 'complete',
      );
      expect(await fileSha256(b.received(a, incoming).path), checksum);
      // The platform can fail after writing a partial temporary copy.
      await expectLater(
        a.desk.call('chatImport', {'device': b.id}),
        throwsFormatException,
      );
      expect(staging, hasLength(2));
      expect(staging.first.path, isNot(staging.last.path));
      expect(await staging.last.exists(), isFalse);
      final retained = await files
          .list(recursive: true, followLinks: false)
          .where((item) => item is File)
          .toList();
      expect(p.equals(retained.single.path, copy.path), isTrue);
      expect(await fileSha256(original.path), checksum);
      expect(await a.messages(b), hasLength(1));
      expect(await c.desk.entries(a.id, ''), isEmpty);
      expect(await b.desk.entries(b.id, ''), isEmpty);
    },
  );

  test(
    'declining and withdrawing file offers never yields a local copy',
    () async {
      final file = File(p.join(a.shared.path, '请确认.txt'));
      await file.writeAsString('接收需本人确认');
      final item = (await a.desk.entries(a.id, '')).single;
      await a.sendFiles(b, [item]);
      await _until(
        'declinable offer',
        () async => (await b.latest(a))?['kind'] == 'file',
      );
      final declined = (await b.messages(a)).single;
      await b.answer(declined, false);
      await _until(
        'decline receipt',
        () async => (await a.latest(b))?['state'] == 'declined',
      );
      expect((await b.latest(a))?['state'], 'declined');
      expect(await b.received(a, declined).exists(), isFalse);
      await expectLater(b.open(a, declined), throwsFormatException);
      await a.sendFiles(b, [item]);
      await _until('new offer for same file', () async {
        final current = await b.latest(a);
        return current != null && current['id'] != declined['id'];
      });
      final pending = (await b.messages(a)).last;
      expect(pending['offer'], isNotNull);
      await a.desk.call('cancel', {'key': pending['id']});
      await _until(
        'withdrawal',
        () async => (await b.latest(a))?['state'] == 'cancelled',
      );
      await expectLater(b.answer(pending, true), throwsFormatException);
      expect(await b.received(a, pending).exists(), isFalse);
      expect(b.opened, isEmpty);
    },
  );
}
