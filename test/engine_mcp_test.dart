import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';
import 'package:sync_everything/mcp/server.dart';

void main() {
  late Directory sandbox;
  late Desk desktop, phone;
  Future<Desk> node(String platform) async {
    final base = p.join(sandbox.path, platform);
    final desk = Desk(
      (op, args) async {
        switch (op) {
          case 'info':
            return {
              'platform': platform,
              'name': platform,
              'root': p.join(base, 'Share'),
              'chatRoot': p.join(base, 'SyncDesk', 'Chats'),
              'thumbRoot': p.join(base, 'SyncDesk', 'Thumbnails'),
              'syncRoot': p.join(base, 'SyncDesk', 'FolderSync'),
            };
          case 'load':
          case 'save':
            return null;
          case 'stats':
            return {'model': 'private-model'};
          default:
            throw UnsupportedError(op);
        }
      },
      testing: true,
      port: 0,
    );
    await desk.start();
    return desk;
  }

  Future<Json> call(String tool, [Json args = const {}]) =>
      desktop.mcpCall('syncdesk_$tool', args);

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('syncdesk-mcp-');
    desktop = await node('Windows');
    phone = await node('Android');
    desktop.notice(phone.hello, '127.0.0.1');
    await desktop.pair(phone.id, phone.issuePin(desktop.id));
    await Future.wait([desktop.check(phone.id), phone.check(desktop.id)]);
  });

  tearDown(() async {
    await Future.wait([desktop.stop(), phone.stop()]);
    final path = await sandbox.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), path) &&
        p.basename(path).startsWith('syncdesk-mcp-')) {
      await sandbox.delete(recursive: true);
    }
  });

  test(
    'read tools omit non-contacts and secrets, preserve unread, and paginate',
    () async {
      final stranger = randomKey();
      desktop.notice({...phone.hello, 'id': stranger}, '127.0.0.1');
      final status = await call('get_status');
      expect(status, {
        'name': 'Windows',
        'platform': 'Windows',
        'onlineCount': 1,
        'network': 'online',
      });
      final devices = await call('list_devices');
      expect((devices['devices'] as List).map((d) => d['id']), [
        'local',
        phone.id,
      ]);
      for (final message in ['甲', '乙', '丙']) {
        await phone.remote(desktop.id, 'chat', {
          'id': randomKey(),
          'text': message,
        });
      }
      final page = await call('read_messages', {
        'device': phone.id,
        'limit': 2,
      });
      expect((page['messages'] as List).map((m) => m['text']), ['乙', '丙']);
      expect(page['hasMore'], isTrue);
      final previous = await call('read_messages', {
        'device': phone.id,
        'before': page['nextBefore'],
      });
      expect(previous['messages'].single['text'], '甲');
      expect(previous['nextBefore'], isNull);
      final chats = await call('list_chats');
      expect(chats['chats'].last['unread'], 3);
      expect(chats['chats'].last['latest']['text'], '丙');
      final visible = jsonEncode([status, devices, chats, page, previous]);
      for (final hidden in [
        stranger,
        '127.0.0.1',
        desktop.secret,
        desktop.trusted[phone.id]['token'],
        'private-model',
        'syncdesk-mcp-',
      ]) {
        expect(visible, isNot(contains(hidden)));
      }
      await expectLater(
        call('read_messages', {'device': stranger}),
        throwsFormatException,
      );
      await expectLater(
        call('read_messages', {
          'device': 'local',
          'before': page['nextBefore'],
        }),
        throwsFormatException,
      );
    },
  );

  test(
    'invalid requests do not partially send or route to ordinary RPC',
    () async {
      await expectLater(
        desktop.call('syncdesk_list_devices'),
        throwsFormatException,
      );
      await expectLater(
        desktop.mcpCall('chatSend', {'text': 'x'}),
        throwsFormatException,
      );
      await expectLater(
        call('get_status', {'op': 'state'}),
        throwsFormatException,
      );
      for (final limit in [0, 51, 1.5, null, '10']) {
        await expectLater(
          call('read_messages', {'device': 'local', 'limit': limit}),
          throwsFormatException,
        );
      }
      for (final devices in [
        [],
        ['local', 'Android'],
        ['local', randomKey()],
        ['local', null],
        List.filled(21, 'local'),
      ]) {
        await expectLater(
          call('send_text', {'devices': devices, 'text': 'x'}),
          throwsFormatException,
        );
      }
      await expectLater(
        call('send_text', {
          'devices': ['local'],
          'text': 'x' * 8001,
        }),
        throwsFormatException,
      );
      expect(
        (await call('read_messages', {'device': 'local'}))['messages'],
        isEmpty,
      );
    },
  );

  test(
    'offline messages are queued once per distinct contact and saved locally',
    () async {
      await desktop.setActive(false);
      final sent = await call('send_text', {
        'devices': ['local', desktop.id, phone.id, phone.id],
        'text': '你好',
      });
      expect(sent['count'], 2);
      expect(sent['results'].first['state'], 'sent');
      expect(sent['results'].last['queued'], isTrue);
      final remote = await call('read_messages', {'device': phone.id});
      expect(remote['messages'].single['id'], sent['results'].last['id']);
      expect((await call('list_transfers'))['transfers'], isEmpty);
    },
  );

  test(
    'validate every path before saving, reject links and private directories',
    () async {
      final good = await File(
        p.join(desktop.share.root.path, '附件.txt'),
      ).writeAsString('内容');
      final profile = p.join(sandbox.path, 'Windows', 'SyncDesk');
      final link = await Link(
        p.join(sandbox.path, 'link'),
      ).create(desktop.share.root.path);
      for (final bad in [
        r'\\host\share\file.txt',
        r'\\?\C:\file.txt',
        r'\\.\NUL',
        r'C:\aux.txt',
        'relative',
        good.parent.path,
        p.join(link.path, '附件.txt'),
        p.join(profile, 'Chats', 'messages.sqlite'),
        p.join(profile, 'FolderSync', 'folders.sqlite'),
        p.join(profile, 'Thumbnails', 'thumbnails.sqlite'),
        '${good.path}:stream',
        '${good.path}.absent',
        'x' * 4097,
      ]) {
        await expectLater(
          call('send_files', {
            'devices': ['local', phone.id],
            'paths': [good.path, bad],
          }),
          throwsFormatException,
        );
      }
      expect(
        (await call('read_messages', {'device': 'local'}))['messages'],
        isEmpty,
      );
      expect((await call('list_transfers'))['transfers'], isEmpty);
    },
    skip: !Platform.isWindows,
  );

  test(
    'MCP JSON-RPC delivers offline group text and file exactly once on reconnect',
    () async {
      final server = McpServer(desktop.mcpCall);
      var seq = 0;
      Future<Json> request(
        String method,
        Json params, {
        bool notification = false,
      }) async {
        final frame = jsonEncode({
          'jsonrpc': '2.0',
          'method': method,
          'params': params,
          if (!notification) 'id': ++seq,
        });
        final responses = <Json>[];
        await server.serve(
          Stream.value(utf8.encode('$frame\n')),
          (bytes) => responses.add(jsonDecode(utf8.decode(bytes))),
        );
        if (notification) {
          expect(responses, isEmpty);
          return {};
        }
        final response = responses.single;
        expect(response['id'], seq);
        expect(response['error'], isNull);
        return response['result'];
      }

      Future<Json> tool(String name, Json args) async {
        final result = await request('tools/call', {
          'name': 'syncdesk_$name',
          'arguments': args,
        });
        expect(result['isError'], isFalse, reason: result.toString());
        expect(
          jsonDecode(result['content'].single['text']),
          result['structuredContent'],
        );
        return result['structuredContent'];
      }

      final handshake = await request('initialize', {
        'protocolVersion': '2025-11-25',
        'capabilities': {},
        'clientInfo': {'name': 'syncdesk-test', 'version': '1'},
      });
      expect(handshake['protocolVersion'], '2025-11-25');
      await request('notifications/initialized', {}, notification: true);
      await phone.setActive(false);
      await desktop.check(phone.id);
      expect((await tool('get_status', {}))['onlineCount'], 0);
      final devices = ['local', phone.id];
      const text = '离线群发 📱';
      const contents = '仅发送此附件\n测试';
      final file = await File(
        p.join(desktop.share.root.path, '联测.txt'),
      ).writeAsString(contents);
      final size = await file.length();
      final texts = await tool('send_text', {'devices': devices, 'text': text});
      final files = await tool('send_files', {
        'devices': devices,
        'paths': [file.path],
      });
      for (final result in [texts, files]) {
        expect(result['count'], 2);
        expect(result['results'].first['queued'], isFalse);
        expect(result['results'].last['queued'], isTrue);
        expect(
          result['results'].first['id'],
          isNot(result['results'].last['id']),
        );
      }
      await file.delete();
      final local =
          (await tool('read_messages', {'device': 'local'}))['messages']
              as List;
      expect(local.map((m) => m['id']), [
        texts['results'].first['id'],
        files['results'].first['id'],
      ]);
      expect(local.first['text'], text);
      expect(local.last['state'], 'complete');
      Future<Json> progress() async => (await tool('list_transfers', {
        'device': phone.id,
      }))['transfers'].single;
      final task = await progress();
      expect(task['id'], files['results'].last['id']);
      expect(task['done'], 0);
      expect(task['total'], size);
      expect(
        (await phone.call('chatList', {'device': desktop.id}))['messages'],
        isEmpty,
      );

      await phone.setActive(true);
      desktop.notice(phone.hello, '127.0.0.1');
      phone.notice(desktop.hello, '127.0.0.1');
      await Future.wait([desktop.check(phone.id), phone.check(desktop.id)]);
      final watch = Stopwatch()..start();
      while (true) {
        final status = await progress();
        final page = await tool('read_messages', {'device': phone.id});
        expect(page['messages'], hasLength(2));
        if (status['state'] == 'complete' &&
            page['messages'].first['state'] == 'sent') {
          expect(status['id'], task['id']);
          expect(status['done'], size);
          expect(status['total'], size);
          break;
        }
        if (watch.elapsed > const Duration(seconds: 12)) {
          fail('Delivery stalled: $status');
        }
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
      final received =
          (await phone.call('chatList', {'device': desktop.id}))['messages']
              as List;
      expect(received.map((row) => row['id']).toSet(), {
        texts['results'].last['id'],
        task['id'],
      });
      expect(received, hasLength(2));
      expect(
        received.singleWhere((row) => row['kind'] == 'text')['text'],
        text,
      );
      final attachment = received.singleWhere((row) => row['kind'] == 'file');
      expect(attachment['state'], 'complete');
      final saved = File(
        p.join(
          sandbox.path,
          'Android',
          'SyncDesk',
          'Chats',
          'Files',
          desktop.id,
          attachment['id'],
          attachment['name'],
        ),
      );
      expect(await saved.readAsString(), contents);
      expect(await phone.share.root.list().isEmpty, isTrue);
    },
    skip: !Platform.isWindows,
  );

  test(
    'offline chat files expose message IDs and progress, never source paths',
    () async {
      await desktop.setActive(false);
      final file = await File(
        p.join(desktop.share.root.path, '文件.md'),
      ).writeAsString('文件');
      final sent = await call('send_files', {
        'devices': ['local', phone.id],
        'paths': [file.path],
      });
      expect(sent['count'], 2);
      expect(sent['results'].first['state'], 'complete');
      final rows = await call('read_messages', {'device': phone.id});
      final tasks = await call('list_transfers', {
        'device': phone.id,
        'limit': 1,
      });
      final task = tasks['transfers'].single;
      expect(task['id'], sent['results'].last['id']);
      expect(task['id'], rows['messages'].single['id']);
      expect(task['outgoing'], isTrue);
      expect(task['done'], 0);
      expect(task['total'], await file.length());
      expect(
        (await call('list_transfers', {'device': 'local'}))['transfers'],
        isEmpty,
      );
      final visible = jsonEncode([sent, rows, tasks]);
      for (final hidden in [
        'syncdesk-mcp-',
        '"key"',
        '"path"',
        '"receipt"',
        '"batch"',
      ]) {
        expect(visible, isNot(contains(hidden)));
      }
    },
    skip: !Platform.isWindows,
  );
}
