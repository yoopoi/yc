import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/storage.dart';

import 'drop_fixture.dart';

const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';
const _gif = 'R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==';

class _Host extends DropNode {
  _Host(super.root, super.platform);
  final decoded = <Json>[], savedFiles = <Json>[];
  Completer<void>? gate;
  String get chat => '${root.path}-chats';

  @override
  Future<dynamic> native(String op, Json args) async {
    if (op == 'info') {
      return {
        ...(await super.native(op, args) as Json),
        'thumbRoot': '${root.path}-covers',
        'chatRoot': chat,
      };
    }
    if (op == 'thumbnail' || op == 'chatExport') {
      expect(p.isWithin(p.join(chat, 'Files'), args['path']), isTrue);
      if (op == 'chatExport') {
        savedFiles.add(args);
        return p.basename(args['path']);
      }
      decoded.add(args);
      await gate?.future;
      if (args['metadata'] == true) {
        return {'durationMs': 27324, 'data': _png};
      }
      return _png;
    }
    return super.native(op, args);
  }

  Future<Json> keep(String name, [List<int>? data]) async {
    await file(name).writeAsBytes(data ?? [1, 2, 3]);
    final item = (await desk.entries(
      id,
      '',
    )).singleWhere((r) => r['name'] == name);
    await desk.call('chatSend', {
      'device': id,
      'items': [item],
    });
    final page = await desk.call('chatList', {'device': id});
    final row = (page['messages'] as List).last;
    return {'device': id, 'id': row['id']};
  }
}

void main() {
  late Directory box;
  late _Host phone;
  setUp(() async {
    box = await Directory.systemTemp.createTemp('syncdesk-chat-media-');
    phone = _Host(Directory(p.join(box.path, 'phone')), 'Android');
    await phone.start();
  });
  tearDown(() async {
    await phone.desk.stop();
    final target = await box.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), target) &&
        p.basename(target).startsWith('syncdesk-chat-media-')) {
      await box.delete(recursive: true);
    }
  });

  test(
    'video cover and duration are shared, cached and removed with the message',
    () async {
      final args = await phone.keep('片段.MP4');
      final results = await Future.wait(
        List.generate(8, (_) => phone.desk.call('chatThumbnail', args)),
      );
      for (final hit in results) {
        expect(hit['bytes'], base64Decode(_png));
        expect(hit['durationMs'], 27324);
      }
      expect(phone.decoded.single['size'], 256);
      expect((await phone.desk.snapshot())['thumbnailCount'], 1);
      await phone.desk.stop();
      await phone.start();
      expect(
        (await phone.desk.call('chatThumbnail', args))['durationMs'],
        27324,
      );
      expect(phone.decoded, hasLength(1));
      final recent = await phone.desk.call('chatSearch', {
        'device': phone.id,
        'category': 'recent',
      });
      expect(recent['messages'], isEmpty);
      await phone.desk.call('chatDelete', args);
      expect((await phone.desk.snapshot())['thumbnailCount'], 0);
      await expectLater(
        phone.desk.call('chatThumbnail', args),
        throwsFormatException,
      );
    },
  );

  test(
    'bounded GIF bytes stay out of disk cache and low power or ink uses a still',
    () async {
      final image = base64Decode(_gif);
      final args = {...await phone.keep('a.GIF', image), 'animate': true};
      expect((await phone.desk.call('chatThumbnail', args))['bytes'], image);
      expect(phone.decoded, isEmpty);
      expect((await phone.desk.snapshot())['thumbnailCount'], 0);
      for (final mode in ['powerSave', 'eink']) {
        phone.desk.settings[mode] = true;
        expect(
          (await phone.desk.call('chatThumbnail', args))['bytes'],
          base64Decode(_png),
        );
        phone.desk.settings[mode] = false;
      }
      expect(phone.decoded, hasLength(1));
      final huge = await phone.keep('b.gif', image..[7] = 255);
      expect(
        (await phone.desk.call('chatThumbnail', {
          ...huge,
          'animate': true,
        }))['bytes'],
        base64Decode(_png),
      );
    },
  );

  test(
    'Office covers, PDF and camera files are local and leave unrelated files alone',
    () async {
      final book = Archive()
        ..addFile(
          ArchiveFile.string(
            'word/document.xml',
            '<document><body><p><t>会议纪要</t></p></body></document>',
          ),
        );
      final doc = await phone.keep('报告.docx', ZipEncoder().encodeBytes(book));
      expect((await phone.desk.call('chatThumbnail', doc))['lines'], ['会议纪要']);
      for (final ext in ['pdf', 'heic', 'cr2']) {
        final args = await phone.keep('附件.$ext');
        expect(
          (await phone.desk.call('chatThumbnail', args))['bytes'],
          base64Decode(_png),
        );
      }
      final code = await phone.keep('index.ts');
      expect(await phone.desk.call('chatThumbnail', code), isEmpty);
      expect(phone.decoded, hasLength(3));
    },
  );

  test(
    'exports resolve an attachment and reject missing, unrelated and non-media selections',
    () async {
      final photo = await phone.keep('假期.jpg');
      for (final action in ['album', 'downloads', 'share']) {
        final result = await phone.desk.call('chatExport', {
          ...photo,
          'action': action,
          'path': phone.file('other').path,
        });
        expect(result['name'], '假期.jpg');
        expect(phone.savedFiles.last['action'], action);
      }
      final other = await phone.keep('报告.pdf');
      for (final args in [
        {...other, 'action': 'album'},
        {...photo, 'action': 'save'},
        {...photo, 'device': randomKey(), 'action': 'share'},
        {...photo, 'id': randomKey(), 'action': 'downloads'},
      ]) {
        await expectLater(
          phone.desk.call('chatExport', args),
          throwsFormatException,
        );
      }
      expect(phone.savedFiles, hasLength(3));
      final text = await phone.desk.call('chatSend', {
        'device': phone.id,
        'text': 'text',
      });
      await expectLater(
        phone.desk.call('chatThumbnail', {...text, 'device': phone.id}),
        throwsFormatException,
      );
    },
  );

  test(
    'clearing the cache during native decode does not republish a stale cover',
    () async {
      final photo = await phone.keep('test.png');
      final ready = phone.gate = Completer<void>();
      final request = phone.desk.call('chatThumbnail', photo);
      await awaitDrop(() async => phone.decoded.isNotEmpty);
      await phone.desk.call('clearThumbnails');
      ready.complete();
      expect(await request, isEmpty);
      expect((await phone.desk.snapshot())['thumbnailCount'], 0);
    },
  );
}
