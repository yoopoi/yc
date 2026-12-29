import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/chat_store.dart';
import 'package:sync_everything/engine/storage.dart';

import 'drop_fixture.dart';

class _Host extends DropNode {
  _Host(Directory base, String platform)
    : chats = Directory(p.join(base.path, platform, 'Chats')),
      super(Directory(p.join(base.path, platform, 'Public')), platform);
  final Directory chats;
  bool failSave = false;
  Completer<void>? blocked;
  @override
  Future<dynamic> native(String op, Json args) async {
    if (op == 'info') {
      return {
        ...await super.native(op, args) as Json,
        'chatRoot': chats.path,
        'thumbRoot': p.join(chats.parent.path, 'Covers'),
      };
    }
    if (op == 'save') {
      await blocked?.future;
      if (failSave) throw const FileSystemException('模拟保存失败');
    }
    if (op == 'import') {
      await File(p.join(args['dir'], 'draft.txt')).writeAsString('draft');
      return 1;
    }
    return super.native(op, args);
  }
}

void main() {
  late Directory sandbox;
  late _Host pc, phone;
  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('syncdesk-clear-local-');
    pc = _Host(sandbox, 'Windows');
    phone = _Host(sandbox, 'Android');
    await Future.wait([pc.start(), phone.start()]);
  });
  tearDown(() async {
    if (pc.blocked?.isCompleted == false) pc.blocked!.complete();
    pc.failSave = false;
    await Future.wait([pc.desk.stop(), phone.desk.stop()]);
    final path = await sandbox.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), path) &&
        p.basename(path).startsWith('syncdesk-clear-local-')) {
      await sandbox.delete(recursive: true);
    }
  });

  test(
    'local erase includes offline queues, message copies, drafts and summaries but no external files',
    () async {
      await pc.pair(phone);
      final self = pc.id;
      final token = pc.desk.trusted[phone.id]['token'];
      await pc.desk.setActive(false);
      pc.desk.settings['theme'] = 'dark';
      await phone.desk.call('chatSend', {'text': '对端本地'});
      await pc.desk.call('chatSend', {'text': '本地'});
      await pc.desk.call('chatSend', {'device': phone.id, 'text': '排队文本'});
      final original = await pc.file('original.txt').writeAsString('original');
      await pc.desk.call('chatSend', {
        'device': phone.id,
        'items': await pc.desk.entries(self, ''),
      });
      final t = (await pc.tasks()).single;
      final file = File(
        p.join(pc.chats.path, 'Files', phone.id, t['key'], t['name']),
      );
      expect(await file.readAsString(), 'original');
      final other = await File(
        p.join(file.parent.path, 'export.txt'),
      ).writeAsString('export');
      final draft = (await pc.desk.call('chatDraftAdd', {
        'device': self,
        'source': 'picker',
      }))['items'].single;
      final copy = File(
        p.join(pc.chats.path, 'Files', self, draft['token'], draft['name']),
      );
      expect(await copy.exists(), isTrue);
      expect(await pc.desk.call('clearLocalContent'), {'count': 3});
      expect(pc.desk.active, isFalse);
      expect(await original.readAsString(), 'original');
      expect(await other.readAsString(), 'export');
      expect(await file.exists(), isFalse);
      expect(await copy.exists(), isFalse);
      expect(
        (await pc.desk.call('chatDraftList', {'device': self}))['items'],
        isEmpty,
      );
      await pc.desk.stop();
      await pc.start();
      expect(pc.id, self);
      expect(pc.desk.trusted[phone.id]['token'], token);
      expect(pc.desk.settings['theme'], 'dark');
      expect((await pc.desk.snapshot())['chats'], isEmpty);
      expect(await pc.tasks(), isEmpty);
      expect(
        (await phone.desk.call('chatList'))['messages'].single['text'],
        '对端本地',
      );
      expect(
        (await phone.desk.call('chatList', {'device': self}))['messages'],
        isEmpty,
      );
      await pc.desk.call('chatSend', {'text': '新的数据'});
      expect(
        (await pc.desk.call('chatList'))['messages'].single['text'],
        '新的数据',
      );
    },
  );

  test(
    'concurrent sends are blocked and failed preflight retains local content',
    () async {
      await pc.desk.call('chatSend', {'text': 'retain'});
      await expectLater(
        pc.desk.call('clearLocalContent', {'path': sandbox.path}),
        throwsFormatException,
      );
      pc.failSave = true;
      await expectLater(
        pc.desk.call('clearLocalContent'),
        throwsA(isA<FileSystemException>()),
      );
      pc.failSave = false;
      expect(
        (await pc.desk.call('chatList'))['messages'].single['text'],
        'retain',
      );
      pc.blocked = Completer<void>();
      final clearing = pc.desk.call('clearLocalContent');
      await expectLater(
        pc.desk.call('chatSend', {'text': 'blocked'}),
        throwsFormatException,
      );
      await expectLater(
        pc.desk.call('clearLocalContent'),
        throwsFormatException,
      );
      pc.blocked!.complete();
      expect(await clearing, {'count': 1});
      expect(pc.desk.active, isTrue);
    },
  );

  test(
    'a large clear resets read state and removes a shared local copy once',
    () async {
      final store = ChatStore(Directory(p.join(sandbox.path, 'Isolated')));
      await store.open();
      addTearDown(store.close);
      final self = randomKey(), peer = randomKey(), shared = randomKey();
      final dir = await Directory(
        p.join(store.root.path, 'Files', self, shared),
      ).create(recursive: true);
      final copy = await File(
        p.join(dir.path, 'note.txt'),
      ).writeAsString('note');
      store.putBatch([
        for (int i = 0; i < 502; i++)
          {
            'id': randomKey(),
            'peer': peer,
            'kind': 'text',
            'state': 'received',
            'text': 'row $i',
            'mine': false,
            'at': i,
          },
        for (final key in [peer, self])
          {
            'id': randomKey(),
            'peer': key,
            'kind': 'file',
            'name': 'note.txt',
            'localAttachment': shared,
            'state': 'complete',
            'mine': true,
            'at': 600,
          },
      ]);
      expect(await store.eraseAll(self), 504);
      expect(await copy.exists(), isFalse);
      expect(store.summaries(), isEmpty);
      expect(await store.eraseAll(self), 0);
    },
  );
}
