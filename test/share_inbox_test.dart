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
