import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

// Observe the real download before its receipt releases the source file.
// Both the normal request and the other paired device's request use TLS.
class _Client extends Desk {
  _Client(super.native) : super(testing: true, port: 0);

  Desk? replayFrom;
  final denied = <String>{};
  final leaked = <String>{};

  @override
  Future<HttpClientResponse> request(
    String key,
    String op, {
    Json? data,
    String? path,
    String? range,
    Stream<List<int>>? stream,
    int? length,
    bool head = false,
    Map<String, String>? headers,
  }) async {
    final other = replayFrom;
    if (other != null && (op == 'version' || op == 'file')) {
      try {
        final response = await other.request(
          key,
          op,
          data: data,
          path: path,
          range: range,
          headers: headers,
        );
        await response.drain<void>();
        leaked.add(op);
      } on FormatException {
        denied.add(op);
      }
    }
    return super.request(
      key,
      op,
      data: data,
      path: path,
      range: range,
      stream: stream,
      length: length,
      head: head,
      headers: headers,
    );
  }
}

Future<void> _until(String reason, FutureOr<bool> Function() predicate) async {
  final clock = Stopwatch()..start();
  while (!await predicate()) {
    if (clock.elapsed > const Duration(seconds: 12)) fail(reason);
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
}

class _Node {
  _Node(this.name, Directory sandbox, {this.android = false})
    : root = Directory(p.join(sandbox.path, name, 'public')),
      inbox = Directory(p.join(sandbox.path, name, 'private'));

  final String name;
  final bool android;
  final Directory root, inbox;
  Directory get chats => Directory(p.join(root.parent.path, 'Chats'));
  bool withChats = false;
  Future<void> Function(Json data)? beforeSave;
  int _sequence = 0;
  String? config;
  late _Client desk;
  String get id => desk.id;

  File file(String name) => File(p.join(root.path, name));

  Future<File> stage(String name, String text) async {
    final suffix = (++_sequence).toString().padLeft(12, '0');
    final folder = await Directory(
      p.join(inbox.path, 'e3a73aa0-01e1-4d31-9320-$suffix'),
    ).create(recursive: true);
    return File(p.join(folder.path, name)).writeAsString(text);
  }

  Future<dynamic> _native(String op, Json args) async {
    switch (op) {
      case 'info':
        return {
          'name': name,
          'platform': android ? 'Android' : 'Windows',
          'root': root.path,
          if (withChats) 'chatRoot': chats.path,
          if (android) 'sharedInboxRoot': inbox.path,
        };
      case 'sharedInbox':
        final files = <Json>[];
        await for (final entry in inbox.list(
          recursive: true,
          followLinks: false,
        )) {
          if (entry is! File) continue;
          final stat = await entry.stat();
          if (stat.type != FileSystemEntityType.file) continue;
          files.add({
            'path': entry.path,
            'name': p.basename(entry.path),
            'size': stat.size,
            'dir': false,
          });
        }
        return {'files': files, 'importing': false};
      case 'stats':
        return <String, dynamic>{};
      case 'load':
        return config;
      case 'save':
        if (beforeSave != null) await beforeSave!(jsonDecode(args['data']));
        config = args['data'] as String;
        return null;
      default:
        throw UnsupportedError(op);
    }
  }

  Future<void> start() async {
    if (android) await inbox.create(recursive: true);
    desk = _Client(_native);
    await desk.start();
  }

  Future<void> enableChats() async {
    await desk.stop();
    withChats = true;
    await start();
  }

  File attachment(String token, String name) =>
      File(p.join(chats.path, 'Files', id, token, name));

  Future<void> pair(_Node peer) async {
    desk.notice(peer.desk.hello, '127.0.0.1');
    await desk.pair(peer.id, peer.desk.issuePin());
    await discover(peer);
  }

  // The TLS servers use ephemeral ports in tests. Only the discovery
  // announcement is supplied here, never a retry or a second send action.
  Future<void> discover(_Node peer) async {
    await _until('Devices did not reconnect', () async {
      desk.notice(peer.desk.hello, '127.0.0.1');
      peer.desk.notice(desk.hello, '127.0.0.1');
      await Future.wait([desk.check(peer.id), peer.desk.check(id)]);
      return desk.peers[peer.id]?['online'] == true &&
          peer.desk.peers[id]?['online'] == true;
    });
  }

  Future<void> disconnect(_Node peer) async {
    await peer.desk.setActive(false);
    await desk.check(peer.id);
    expect(desk.peers[peer.id]?['online'], isFalse);
  }

  Future<List<Json>> rows([String field = 'tasks']) async =>
      List<Json>.from((await desk.snapshot())[field] ?? const []);

  Future<List<Json>> shared(int count) async {
    late List<Json> files;
    await _until('Expected $count incoming files', () async {
      files = await rows('sharedFiles');
      return files.length == count;
    });
    return files;
  }

  Future<void> send(List<Json> files, List<_Node> targets) async {
    await desk.call('sendShared', {
      'devices': [for (final node in targets) node.id],
      'paths': [for (final file in files) file['path']],
    });
  }

  Future<Json> task(_Node peer) async =>
      (await rows()).singleWhere((t) => t['to'] == peer.id);

  Future<void> waitFor(_Node peer, String state) async {
    await _until('Expected a $state task for ${peer.name}', () async {
      final t = await task(peer);
      if (t['state'] == 'error') fail('Transfer failed: ${t['error']}');
      return t['state'] == state;
    });
  }
}

void main() {
  late Directory sandbox;
  late _Node phone, pc;
  final nodes = <_Node>[];

  Future<_Node> create(String name, {bool android = false}) async {
    final node = _Node(name, sandbox, android: android);
    await node.start();
    nodes.add(node);
    return node;
  }

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('syncdesk-inbox-');
    phone = await create('phone', android: true);
    pc = await create('pc');
    await phone.pair(pc);
  });

  tearDown(() async {
    await Future.wait([for (final node in nodes) node.desk.stop()]);
    nodes.clear();
    final root = await sandbox.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), root) &&
        p.basename(root).startsWith('syncdesk-inbox-')) {
      await sandbox.delete(recursive: true);
    }
  });

  test(
    'local clear discards staged shares but preserves external originals',
    () async {
      await phone.enableChats();
      final source = await phone.file('sample.txt').writeAsString('original');
      final staged = await phone.stage('sample.txt', 'private copy');
      await phone.shared(1);
      await phone.desk.call('clearLocalContent');
      expect(await staged.exists(), isFalse);
      expect(await source.readAsString(), 'original');
      expect(await phone.rows('sharedFiles'), isEmpty);
      expect(phone.desk.trusted.containsKey(pc.id), isTrue);
    },
  );

  test('system shares auto-receive outside the public source folder', () async {
    const name = '工作 文档.md';
    final source = await phone.stage(name, '仅分享这一份');
    await phone.file(name).writeAsString('共享目录原件');
    final files = await phone.shared(1);
    final item = files.single;
    expect(item['name'], name);
    expect(item['size'], await source.length());
    expect(item['path'], isA<String>());
    expect(p.isAbsolute(item['path']), isFalse);
    expect(jsonEncode(item), isNot(contains(jsonEncode(source.path))));
    expect(pc.desk.trusted[phone.id]['write'], isFalse);
    await phone.send(files, [pc]);
    await phone.waitFor(pc, 'complete');
    expect(await pc.file(name).readAsString(), '仅分享这一份');
    expect(await phone.file(name).readAsString(), '共享目录原件');
    expect(await pc.rows('offers'), isEmpty);
    await phone.shared(0);
    await _until(
      'Staging copy retained after receipt',
      () async => !await source.exists(),
    );
  });

  test(
    'chat shares reuse the private inode across offline recipients',
    () async {
      await phone.enableChats();
      final tablet = await create('tablet', android: true);
      await phone.pair(tablet);
      await phone.disconnect(tablet);
      await phone.disconnect(pc);
      const name = '分享 🚲.bin';
      final original = await phone.file(name).writeAsString('外部原件');
      final staged = await phone.stage(name, '已授权导入的内容');
      final files = await phone.shared(1);
      File? attachment;
      phone.beforeSave = (data) async {
        final rows = data['pendingChatImport'];
        if (rows == null) return;
        expect(rows, hasLength(3));
        final token = rows[0]['localAttachment'] as String;
        expect(rows.every((row) => row['localAttachment'] == token), isTrue);
        expect(data.containsKey('stagedChatShares'), isFalse);
        final reserved = jsonDecode(phone.config!)['stagedChatShares'];
        expect(reserved[token]['ref'], files.single['path']);
        expect(jsonEncode(reserved), isNot(contains(jsonEncode(staged.path))));
        attachment = phone.attachment(token, name);
        expect(await staged.exists(), isFalse);
        expect(await attachment!.readAsString(), '已授权导入的内容');
        expect(
          await FileSystemEntity.identical(original.path, attachment!.path),
          isFalse,
        );
      };
      await phone.send(files, [phone, tablet, pc]);
      phone.beforeSave = null;
      expect(await staged.exists(), isFalse);
      expect(await attachment!.readAsString(), '已授权导入的内容');
      final jobs = await phone.rows();
      expect(jobs, hasLength(2));
      await Future.wait([
        for (final job in jobs) phone.desk.call('cancel', {'key': job['key']}),
      ]);
      await phone.enableChats();
      expect(
        (await phone.rows()).every((job) => job['state'] == 'cancelled'),
        isTrue,
      );
      final local = await phone.desk.call('chatList', {'device': phone.id});
      expect(local['messages'], hasLength(1));
      expect(await attachment!.readAsString(), '已授权导入的内容');
      expect(await original.readAsString(), '外部原件');
      await phone.shared(0);
    },
  );

  test(
    'failed publication and a crash before commit leave the inbox retryable',
    () async {
      await phone.enableChats();
      final inputs = [
        await phone.stage('文档.txt', '第一份'),
        await phone.stage('文档.txt', '第二份'),
      ];
      final selection = await phone.shared(2);
      late String stagedConfig;
      phone.beforeSave = (data) async {
        if (data['pendingChatImport'] == null) return;
        stagedConfig = phone.config!;
        throw const FileSystemException('模拟队列保存失败');
      };
      await expectLater(
        phone.send(selection, [phone, pc]),
        throwsA(isA<FileSystemException>()),
      );
      phone.beforeSave = null;
      expect(await phone.rows(), isEmpty);
      await phone.shared(2);
      final snapshot = jsonDecode(stagedConfig) as Json;
      final reservations = snapshot['stagedChatShares'] as Json;
      expect(reservations, hasLength(2));
      await phone.desk.stop();
      // Simulate a process kill with one moved file and one partial copy.
      for (final token in reservations.keys) {
        final entry = reservations[token];
        final source = inputs.singleWhere(
          (file) => p.basename(file.parent.path) == entry['ref'],
        );
        final target = phone.attachment(token, entry['name']);
        expect(await target.parent.exists(), isFalse);
        await target.parent.create(recursive: true);
        if (token == reservations.keys.first) {
          await movePrivateFile(source, target);
          await source.parent.delete(); // The Android inbox collects empty IDs.
        } else {
          await File(
            p.join(target.parent.path, '.syncdesk-${randomKey()}.part'),
          ).writeAsString('partial');
        }
      }
      phone.config = stagedConfig;
      await phone.start();
      for (final token in reservations.keys) {
        expect(
          await phone.attachment(token, '文档.txt').parent.exists(),
          isFalse,
        );
      }
      expect(await inputs.first.readAsString(), '第一份');
      expect(await inputs.last.readAsString(), '第二份');
      await phone.send(await phone.shared(2), [phone]);
      final local = await phone.desk.call('chatList', {'device': phone.id});
      expect(local['messages'], hasLength(2));
      await phone.shared(0);
    },
  );

  test(
    'an unsent share survives a long offline restart and sends once',
    () async {
      final source = await phone.stage('等待.txt', '重启后接收');
      await phone.disconnect(pc);
      await phone.send(await phone.shared(1), [pc]);
      await phone.waitFor(pc, 'reconnecting');
      final key = (await phone.task(pc))['key'];
      final originalId = phone.id;
      await phone.desk.stop();

      // Age only the saved task. The ten-minute acceptance deadline must
      // start when the recipient actually receives the invitation.
      final saved = jsonDecode(phone.config!) as Json;
      final task = (saved['transfers'] as List).single as Json;
      task['at'] = DateTime.now()
          .subtract(const Duration(minutes: 31))
          .millisecondsSinceEpoch;
      phone.config = jsonEncode(saved);
      await phone.start();
      expect(phone.id, originalId);
      await phone.waitFor(pc, 'reconnecting');
      expect((await phone.task(pc))['key'], key);
      expect(await source.exists(), isTrue);
      await phone.shared(0);
      await pc.desk.setActive(true);
      await phone.discover(pc);
      await phone.waitFor(pc, 'complete');
      expect((await phone.task(pc))['key'], key);
      expect(await pc.file('等待.txt').readAsString(), '重启后接收');
      expect(await pc.rows(), hasLength(1));
      await _until(
        'Restarted share left a private copy',
        () async => !await source.exists(),
      );
    },
  );

  test(
    'recipients are independent and a third paired peer cannot read',
    () async {
      final tablet = await create('tablet', android: true);
      final other = await create('other');
      await phone.pair(tablet);
      await phone.pair(other);
      await phone.disconnect(tablet);
      pc.desk.replayFrom = other.desk;
      final source = await phone.stage('只给两台.txt', '限定接收设备');
      expect(await other.desk.entries(phone.id, ''), isEmpty);
      await phone.send(await phone.shared(1), [pc, tablet]);
      await phone.waitFor(pc, 'complete');
      await phone.waitFor(tablet, 'reconnecting');
      final sent = await phone.task(pc), pending = await phone.task(tablet);
      expect(sent['batch'], pending['batch']);
      expect(sent['key'], isNot(pending['key']));
      expect(sent['done'], await source.length());
      expect(pending['done'], 0);
      expect(pc.desk.leaked, isEmpty);
      expect(pc.desk.denied, {'version', 'file'});
      expect(await other.rows(), isEmpty);
      expect(await other.rows('offers'), isEmpty);
      expect(await other.desk.entries(phone.id, ''), isEmpty);
      expect(await source.exists(), isTrue);
      await tablet.desk.setActive(true);
      await phone.discover(tablet);
      await phone.waitFor(tablet, 'complete');
      for (final recipient in [pc, tablet]) {
        expect(await recipient.file('只给两台.txt').readAsString(), '限定接收设备');
      }
      await _until(
        'Last recipient did not release staging',
        () async => !await source.exists(),
      );
    },
  );

  test('dismiss and cancel release only their private copies', () async {
    final discarded = await phone.stage('忽略.txt', '不发送');
    final pending = await phone.stage('排队.txt', '待发送');
    final original = await phone.file('排队.txt').writeAsString('原件');
    final files = await phone.shared(2);
    final ignored = files.singleWhere((f) => f['name'] == '忽略.txt');
    await phone.desk.call('dismissShared', {
      'paths': [ignored['path']],
    });
    await _until(
      'Dismissed copy still exists',
      () async => !await discarded.exists(),
    );
    expect(await pending.exists(), isTrue);
    await phone.disconnect(pc);
    await phone.send(await phone.shared(1), [pc]);
    await phone.waitFor(pc, 'reconnecting');
    await phone.desk.call('cancel', {'key': (await phone.task(pc))['key']});
    expect((await phone.task(pc))['state'], 'cancelled');
    await _until(
      'Cancelled copy still exists',
      () async => !await pending.exists(),
    );
    expect(await original.readAsString(), '原件');
    await phone.shared(0);
    await pc.desk.setActive(true);
    await phone.discover(pc);
    expect(await pc.rows('offers'), isEmpty);
    expect(await pc.file('排队.txt').exists(), isFalse);
  });

  test(
    'ordinary sendMany queues offline without removing the original',
    () async {
      final file = await phone.file('普通文件.txt').writeAsString('原始数据');
      await phone.disconnect(pc);
      await phone.desk.call('sendMany', {
        'devices': [pc.id],
        'items': await phone.desk.entries(phone.id, ''),
      });
      await phone.waitFor(pc, 'reconnecting');
      await pc.desk.setActive(true);
      await phone.discover(pc);
      await phone.waitFor(pc, 'complete');
      expect(await pc.file('普通文件.txt').readAsString(), '原始数据');
      expect(await file.readAsString(), '原始数据');
    },
  );
}
