import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

const png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';
const gif = 'R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==';

void main() {
  late Directory sandbox;
  late Desk pc, phone;
  late Json clipboard;
  int reads = 0;

  Future<Desk> start(String platform) async {
    final root = p.join(sandbox.path, platform);
    final desk = Desk(
      (op, args) async {
        switch (op) {
          case 'info':
            return {
              'platform': platform,
              'name': platform,
              'root': p.join(root, 'Share'),
              'chatRoot': p.join(root, 'Chats'),
            };
          case 'load':
          case 'save':
            return null;
          case 'stats':
            return {};
          case 'clipboardRead':
            expect(args, isEmpty);
            reads++;
            return clipboard;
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

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('syncdesk-paste-');
    reads = 0;
    clipboard = {'kind': 'image', 'data': png};
    pc = await start('Windows');
    phone = await start('Android');
  });
  tearDown(() async {
    await Future.wait([pc.stop(), phone.stop()]);
    final path = await sandbox.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), path) &&
        p.basename(path).startsWith('syncdesk-paste-')) {
      await sandbox.delete(recursive: true);
    }
  });

  test(
    'local preview only reads once and saves the confirmed image snapshot',
    () async {
      final preview = await pc.call('chatPasteRead');
      expect(preview['bytes'], base64Decode(png));
      expect(preview['name'], endsWith('.png'));
      expect(
        (await pc.call('chatList', {'device': pc.id}))['messages'],
        isEmpty,
      );
      clipboard = {'kind': 'text', 'text': '刚刚更改的剪贴板'};
      final send = pc.call('chatPasteSend', {'device': pc.id, ...preview});
      preview['bytes'][0] = 0;
      final sent = await send;
      expect(reads, 1);
      expect(sent['count'], 1);
      final row = (await pc.call('chatList', {
        'device': pc.id,
      }))['messages'].single;
      expect(row['state'], 'complete');
      expect(row['id'], sent['id']);
      final files = p.join(sandbox.path, 'Windows', 'Chats', 'Files');
      final stored = File(p.join(files, pc.id, row['id'], row['name']));
      expect(await stored.readAsBytes(), base64Decode(png));
      expect(await Directory(p.join(files, 'Import')).list().isEmpty, isTrue);
      expect((await pc.snapshot())['tasks'], isEmpty);
      expect(await pc.share.root.list().isEmpty, isTrue);
      expect(await phone.call('chatPasteRead'), {'text': clipboard['text']});
    },
  );

  test(
    'one copied Android image queues offline and is delivered once by chat',
    () async {
      phone.notice(pc.hello, '127.0.0.1');
      await phone.pair(pc.id, pc.issuePin(phone.id));
      await pc.setActive(false);
      await phone.check(pc.id);
      clipboard = {
        'kind': 'files',
        'files': [
          {'name': '演示.GIF', 'data': gif},
        ],
      };
      final preview = await phone.call('chatPasteRead');
      expect(preview['name'], '演示.GIF');
      final sent = await phone.call('chatPasteSend', {
        'device': pc.id,
        ...preview,
      });
      expect((await phone.snapshot())['tasks'].single['state'], 'reconnecting');
      await pc.setActive(true);
      pc.notice(phone.hello, '127.0.0.1');
      phone.notice(pc.hello, '127.0.0.1');
      await Future.wait([pc.check(phone.id), phone.check(pc.id)]);
      final watch = Stopwatch()..start();
      while ((await phone.snapshot())['tasks'].single['state'] != 'complete') {
        if (watch.elapsed > const Duration(seconds: 12)) {
          fail('No attachment receipt');
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final row = (await pc.call('chatList', {
        'device': phone.id,
      }))['messages'].single;
      expect(row['id'], sent['id']);
      expect(row['state'], 'complete');
      final copy = File(
        p.join(
          sandbox.path,
          'Windows',
          'Chats',
          'Files',
          phone.id,
          row['id'],
          '演示.GIF',
        ),
      );
      expect(await copy.readAsBytes(), base64Decode(gif));
      expect(reads, 1);
    },
  );

  test(
    'invalid content, paths, excess size or a new peer cannot submit an image',
    () async {
      final wrong = base64Decode(png)..[16] = 255;
      final valid = {
        'bytes': base64Decode(png),
        'name': '剪贴板.png',
        'device': pc.id,
      };
      for (final change in <Json>[
        {'name': '../a.png'},
        {'name': r'C:\file.png'},
        {'name': 'a.exe'},
        {'name': 'mismatch.jpg'},
        {'bytes': wrong},
        {'bytes': base64Decode(png).sublist(0, 32)},
        {'bytes': Uint8List(12 * 1024 * 1024 + 1)},
        {'bytes': png},
        {'device': phone.id},
        {'path': 'outside.png'},
      ]) {
        await expectLater(
          pc.call('chatPasteSend', {...valid, ...change}),
          throwsFormatException,
        );
      }
      await expectLater(pc.mcpCall('chatPasteRead', {}), throwsFormatException);
      await expectLater(
        pc.call('chatPasteRead', {'device': phone.id}),
        throwsFormatException,
      );
      expect(reads, 0);
      for (final items in [
        [
          {'name': 'notes.txt', 'data': png},
        ],
        [
          {'name': 'one.png', 'data': png},
          {'name': 'two.png', 'data': png},
        ],
        [
          {'name': 'image.jpg', 'data': png},
        ],
        [
          {'name': 'image.png', 'data': '%%%'},
        ],
      ]) {
        clipboard = {'kind': 'files', 'files': items};
        await expectLater(pc.call('chatPasteRead'), throwsFormatException);
      }
      expect((await pc.snapshot())['chats'], isEmpty);
    },
  );
}
