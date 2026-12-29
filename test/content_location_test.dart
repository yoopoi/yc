import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/storage.dart';

import 'drop_fixture.dart';

const _pixel =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';

class _Host extends DropNode {
  _Host(Directory sandbox, String platform)
    : profile = Directory(p.join(sandbox.path, platform, 'Private')),
      super(Directory(p.join(sandbox.path, platform, 'Shared')), platform);

  final Directory profile;
  Directory? choice;
  bool denyPicker = false, rejectCommit = false;
  Future<void> Function(Json location)? afterLocationSave;
  final bindings = <String>[];
  String get original => p.join(profile.path, 'Chats');
  Future<String> get chatPath async =>
      (await desk.snapshot())['chatRoot'] as String;
  Future<Json> move() => desk.call('moveLocalContent');

  @override
  Future<dynamic> native(String op, Json args) async {
    switch (op) {
      case 'info':
        return {
          ...await super.native(op, args) as Json,
          'chatRoot': original,
          'thumbRoot': p.join(profile.path, 'Thumbnails'),
          'syncRoot': p.join(profile.path, 'FolderSync'),
        };
      case 'pickContentRoot':
        if (denyPicker) throw const FormatException('无权写入此文件夹');
        return choice?.path;
      case 'setContentRoot':
        bindings.add(args['path']);
        return null;
      case 'save':
        final location = jsonDecode(args['data'])['contentLocation'];
        if (rejectCommit && location != null) {
          throw const FileSystemException('模拟新位置保存失败');
        }
        final saved = await super.native(op, args);
        if (location is Json) await afterLocationSave?.call(location);
        return saved;
      case 'import':
        final file = File(p.join(args['dir'], '草稿.txt'));
        await file.writeAsString('尚未发送');
        await file.setLastModified(
          DateTime.fromMillisecondsSinceEpoch(1700012345678),
        );
        return 1;
      case 'thumbnail':
        return _pixel;
    }
    return super.native(op, args);
  }

  Future<List<Json>> messages([String? peer]) async => List<Json>.from(
    (await desk.call('chatList', {'device': peer ?? id}))['messages'],
  );

  Future<Json> attach(String name, {String? to}) async {
    final item = (await desk.entries(
      id,
      '',
    )).singleWhere((item) => item['name'] == name);
    await desk.call('chatSend', {
      'device': to ?? id,
      'items': [item],
    });
    return (await messages(to)).last;
  }
}

void main() {
  late Directory sandbox, target;
  late _Host pc;
  setUp(() async {
    final temp = await Directory.systemTemp.createTemp('hardchat-move-');
    sandbox = Directory(await temp.resolveSymbolicLinks());
    target = await Directory(p.join(sandbox.path, '选中的目录')).create();
    pc = _Host(sandbox, 'Windows')..choice = target;
    await pc.start();
  });
  tearDown(() async {
    pc.rejectCommit = false;
    await pc.desk.stop();
    final path = await sandbox.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), path) &&
        p.basename(path).startsWith('hardchat-move-')) {
      await sandbox.delete(recursive: true);
    }
  });

  test(
    'moving live stores preserves history, attachments and drafts through a restart and a clear',
    () async {
      final sentinel = await File(
        p.join(target.path, '保留.txt'),
      ).writeAsString('外部文件');
      final id = pc.id;
      await pc.desk.call('chatSend', {'text': '转移前的本地消息'});
      final source = await pc.file('图片.png').writeAsBytes(base64Decode(_pixel));
      final message = await pc.attach('图片.png');
      final args = {'device': id, 'id': message['id']};
      await pc.desk.call('chatFavorite', {...args, 'value': true});
      await pc.desk.call('chatThumbnail', args);
      expect((await pc.desk.snapshot())['thumbnailCount'], 1);
      final draft =
          (await pc.desk.call('chatDraftAdd', {
                'device': id,
                'source': 'picker',
              }))['items'].single
              as Json;

      final result = await pc.move();
      final root = result['path'] as String;
      final chats = p.join(root, 'Chats');
      expect(p.dirname(root), target.path);
      expect(p.basename(root), startsWith('硬传数据-'));
      expect(result['bytes'], isPositive);
      expect(result['count'], greaterThanOrEqualTo(5));
      expect(await pc.chatPath, chats);
      expect(pc.bindings.last, chats);
      expect(pc.desk.active, isTrue);
      expect(pc.desk.settings['contentLocation']['root'], root);
      final marker = pc.desk.settings['contentLocation']['marker'];
      expect(marker, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(await File(p.join(root, '.hardchat')).readAsString(), marker);
      for (final path in [
        'Chats/messages.sqlite',
        'Thumbnails/thumbnails.sqlite',
        'FolderSync/folders.sqlite',
      ]) {
        expect(await File(p.join(root, p.fromUri(path))).exists(), isTrue);
      }
      final photo = File(p.join(chats, 'Files', id, message['id'], '图片.png'));
      final pending = File(
        p.join(chats, 'Files', id, draft['token'], '草稿.txt'),
      );
      expect(await photo.readAsBytes(), base64Decode(_pixel));
      expect(await pending.readAsString(), '尚未发送');
      expect(
        await File(p.join(pc.original, 'messages.sqlite')).exists(),
        isFalse,
      );
      expect((await pc.desk.snapshot())['thumbnailCount'], 1);
      // A draft with a different mtime is rejected by _draftCopy at publication.
      await pc.desk.call('chatDraftSend', {
        'device': id,
        'tokens': [draft['token']],
      });
      await pc.desk.stop();
      await pc.start();
      expect(pc.id, id);
      expect(await pc.chatPath, chats);
      final rows = await pc.messages();
      expect(rows, hasLength(3));
      expect(rows.first['text'], '转移前的本地消息');
      expect(rows[1]['favorite'], isTrue);
      expect(rows.last['name'], '草稿.txt');
      expect(
        (await pc.desk.call('chatPreview', args))['size'],
        await photo.length(),
      );
      await pc.desk.call('clearLocalContent');
      expect(await pc.messages(), isEmpty);
      expect((await pc.desk.snapshot())['thumbnailCount'], 0);
      expect(await photo.exists(), isFalse);
      expect(await pending.exists(), isFalse);
      expect(await pc.chatPath, chats);
      expect(await sentinel.readAsString(), '外部文件');
      expect(await source.readAsBytes(), base64Decode(_pixel));
    },
  );

  test(
    'an offline attachment resumes from the migrated copy after restart',
    () async {
      final phone = _Host(sandbox, 'Android');
      await phone.start();
      addTearDown(() => phone.desk.stop());
      await pc.pair(phone);
      await pc.desk.setActive(false);
      await phone.desk.setActive(false);
      final self = pc.id;
      final key = pc.desk.trusted[phone.id]['token'];
      final original = await pc.file('离线.txt').writeAsString('已入队的版本');
      final row = await pc.attach('离线.txt', to: phone.id);
      await original.writeAsString('共享目录中的新版');
      await pc.move();
      expect(pc.desk.active, isFalse);
      await pc.desk.stop();
      await pc.start();
      expect(pc.id, self);
      expect(pc.desk.trusted[phone.id]['token'], key);
      expect((await pc.tasks()).single['key'], row['id']);
      await phone.desk.setActive(true);
      await awaitDrop(() async {
        pc.desk.notice(phone.desk.hello, '127.0.0.1');
        phone.desk.notice(pc.desk.hello, '127.0.0.1');
        await Future.wait([pc.desk.check(phone.id), phone.desk.check(pc.id)]);
        return (await pc.tasks()).single['state'] == 'complete';
      });
      final received = (await phone.messages(self)).single;
      expect(received['id'], row['id']);
      expect(received['state'], 'complete');
      final privateFile = File(
        p.join(await phone.chatPath, 'Files', self, row['id'], '离线.txt'),
      );
      expect(await privateFile.readAsString(), '已入队的版本');
      expect(await original.readAsString(), '共享目录中的新版');
    },
  );

  test(
    'picker cancellation, permissions and conflicting directories leave the original unchanged',
    () async {
      await pc.desk.call('chatSend', {'text': '保留'});
      pc.choice = null;
      expect(await pc.move(), {'cancelled': true});
      pc.denyPicker = true;
      await expectLater(pc.move(), throwsFormatException);
      pc.denyPicker = false;
      await expectLater(
        pc.desk.call('moveLocalContent', {'path': target.path}),
        throwsFormatException,
      );
      for (final conflict in [
        pc.root,
        await pc.dir('不能公开').create(),
        Directory(pc.original),
      ]) {
        pc.choice = conflict;
        await expectLater(pc.move(), throwsFormatException);
        expect(await pc.chatPath, pc.original);
      }
      expect(pc.desk.active, isTrue);
      expect(pc.desk.settings['contentLocation'], isNull);
      expect((await pc.messages()).single['text'], '保留');
      expect(await target.list().isEmpty, isTrue);
    },
  );

  test(
    'an Android profile can move again and refuses an unrelated replacement storage device',
    () async {
      final tablet = _Host(sandbox, 'Android')..choice = target;
      await tablet.start();
      addTearDown(() => tablet.desk.stop());
      await tablet.desk.call('chatSend', {'text': '迁移两次'});
      final first = (await tablet.move())['path'] as String;
      final second = (await tablet.move())['path'] as String;
      expect(first, isNot(second));
      expect(
        await File(p.join(first, 'Chats', 'messages.sqlite')).exists(),
        isFalse,
      );
      final marker = File(p.join(second, '.hardchat'));
      final value = await marker.readAsString();
      await tablet.desk.stop();
      await marker.writeAsString('0' * 64);
      await expectLater(tablet.start(), throwsFormatException);
      expect(
        await File(p.join(tablet.original, 'messages.sqlite')).exists(),
        isFalse,
      );
      await tablet.desk.stop();
      await marker.writeAsString(value);
      await tablet.start();
      expect(await tablet.chatPath, p.join(second, 'Chats'));
      expect((await tablet.messages()).single['text'], '迁移两次');
    },
  );

  test(
    'repeat migration checks the live marker before staging or closing the source',
    () async {
      await pc.desk.call('chatSend', {'text': '保持原位置'});
      final root = (await pc.move())['path'] as String;
      final marker = File(p.join(root, '.hardchat'));
      final expected = await marker.readAsString();
      for (final choice in [
        Directory(root),
        Directory(p.join(root, 'Chats', 'Files')),
      ]) {
        pc.choice = choice;
        await expectLater(pc.move(), throwsFormatException);
      }
      pc.choice = target;
      await marker.writeAsString('0' * 64);
      await expectLater(
        pc.desk.call('clearLocalContent'),
        throwsFormatException,
      );
      await expectLater(pc.move(), throwsFormatException);
      await marker.delete();
      await expectLater(
        pc.desk.call('clearLocalContent'),
        throwsFormatException,
      );
      await expectLater(pc.move(), throwsFormatException);
      expect((await target.list().single).path, root);
      expect(pc.bindings, [p.join(root, 'Chats')]);
      expect(jsonDecode(pc.saved!)['contentLocation']['root'], root);
      expect((await pc.messages()).single['text'], '保持原位置');
      await marker.writeAsString(expected);
      await pc.desk.stop();
      final db = File(p.join(root, 'Chats', 'messages.sqlite'));
      final displaced = await db.rename(p.join(root, 'displaced.sqlite'));
      await expectLater(pc.start(), throwsFormatException);
      await pc.desk.stop();
      expect(await db.exists(), isFalse);
      await displaced.rename(db.path);
      await pc.start();
      expect((await pc.messages()).single['text'], '保持原位置');
    },
  );

  test(
    'a replacement source after commit is left completely untouched',
    () async {
      await pc.file('保留.txt').writeAsString('文件内容');
      final row = await pc.attach('保留.txt');
      final root = (await pc.move())['path'] as String;
      final marker = File(p.join(root, '.hardchat'));
      final attachment = File(
        p.join(root, 'Chats', 'Files', pc.id, row['id'], '保留.txt'),
      );
      pc.afterLocationSave = (saved) async {
        if (saved['root'] == root) return;
        pc.afterLocationSave = null;
        await marker.writeAsString('0' * 64);
      };
      final result = await pc.move();
      expect(result['pendingCleanup'], isTrue);
      expect(await marker.readAsString(), '0' * 64);
      expect(await attachment.readAsString(), '文件内容');
      expect(
        await File(p.join(root, 'Chats', 'messages.sqlite')).exists(),
        isTrue,
      );
      expect(await pc.chatPath, p.join(result['path'], 'Chats'));
      expect((await pc.messages()).single['id'], row['id']);
    },
  );

  test(
    'failure to save the new location restores the database, attachment boundary and durable setting',
    () async {
      await pc.file('note.txt').writeAsString('唯一内容');
      final row = await pc.attach('note.txt');
      final sentinel = await File(
        p.join(target.path, 'keep'),
      ).writeAsString('untouched');
      pc.rejectCommit = true;
      await expectLater(pc.move(), throwsFormatException);
      pc.rejectCommit = false;
      expect(await pc.chatPath, pc.original);
      expect(pc.bindings.last, pc.original);
      expect(pc.desk.settings['contentLocation'], isNull);
      expect(jsonDecode(pc.saved!)['contentLocation'], isNull);
      expect((await target.list().toList()).single.path, sentinel.path);
      expect(await sentinel.readAsString(), 'untouched');
      await pc.desk.call('chatSend', {'text': '恢复后的新消息'});
      await pc.desk.stop();
      await pc.start();
      expect(await pc.chatPath, pc.original);
      final rows = await pc.messages();
      expect(rows.first['id'], row['id']);
      expect(rows.last['text'], '恢复后的新消息');
      final original = File(
        p.join(pc.original, 'Files', pc.id, row['id'], 'note.txt'),
      );
      expect(await original.readAsString(), '唯一内容');
    },
  );
}
