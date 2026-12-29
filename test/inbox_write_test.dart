import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

// Pause the native save *after* Mesh.persist has captured the JSON snapshot.
// Both peers use ephemeral HTTPS ports on loopback. Empty attachments exercise
// the real receive journal and final hash without a separate file server.
class _Peer extends Desk {
  _Peer(Directory root, this.receiver)
    : super(
        (op, args) => _host(root, receiver, op, args),
        port: 0,
        testing: true,
      );

  final _Disk? receiver;
  final versions = Completer<void>();
  final completed = <String>[];

  static Future<dynamic> _host(
    Directory root,
    _Disk? disk,
    String op,
    Json args,
  ) async {
    switch (op) {
      case 'info':
        return {
          'name': p.basename(root.path),
          'root': p.join(root.path, 'share'),
          'chatRoot': p.join(root.path, 'Chats'),
          'platform': 'Android',
        };
      case 'load':
        return null;
      case 'save':
        await disk?.write(jsonDecode(args['data']));
        return null;
      case 'stats':
        return <String, dynamic>{};
      default:
        throw UnsupportedError(op);
    }
  }

  @override
  Future<Json> remote(String key, String op, [Json? args]) async {
    if (op == 'version') {
      await versions.future;
      return {'digest': sha256.convert(const []).toString()};
    }
    if (op == 'receipt') {
      if (args!['state'] == 'complete') completed.add(args['key']);
      return {};
    }
    return super.remote(key, op, args);
  }
}

class _Disk {
  bool pause = false, rejectFinal = false;
  int rejected = 0;
  final writes = <(Json, Completer<void>)>[];
  final saved = <Json>[];

  Future<void> write(Json state) async {
    if (pause) {
      final gate = Completer<void>();
      writes.add((state, gate));
      await gate.future;
    }
    if (rejectFinal &&
        (state['outbox'] as Map?)?.values.any(
              (e) => e['data']['state'] == 'complete',
            ) ==
            true) {
      rejected++;
      throw const FileSystemException('simulated full disk');
    }
    saved.add(state);
  }

  void resume() {
    pause = false;
    for (final entry in writes) {
      if (!entry.$2.isCompleted) entry.$2.complete();
    }
  }
}

Future<void> _until(bool Function() condition) async {
  final timer = Stopwatch()..start();
  while (!condition()) {
    if (timer.elapsed > const Duration(seconds: 8)) fail('inbox write timeout');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  late Directory temp;
  late _Peer sender, receiver;
  late _Disk disk;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('inbox-write-');
    disk = _Disk();
    sender = _Peer(Directory(p.join(temp.path, 'sender')), null);
    receiver = _Peer(Directory(p.join(temp.path, 'receiver')), disk);
    await Future.wait([sender.start(), receiver.start()]);
    sender.notice(receiver.hello, '127.0.0.1');
    await sender.pair(receiver.id, receiver.issuePin(sender.id));
    await Future.wait([sender.check(receiver.id), receiver.check(sender.id)]);
    await receiver.persist();
  });

  tearDown(() async {
    disk.rejectFinal = false;
    disk.resume();
    if (!receiver.versions.isCompleted) receiver.versions.complete();
    await receiver.stop();
    await sender.stop();
    await temp.delete(recursive: true);
  });

  Future<Json> offer(String token) => sender.remote(receiver.id, 'offer', {
    'chat': true,
    'receipt': token,
    'path': 'empty.txt',
    'size': 0,
    'time': 10,
  });

  test(
    'concurrent offers share only a fresh, inclusive settings snapshot',
    () async {
      disk.pause = true;
      final ids = List.generate(5, (_) => randomKey());
      final replies = <String>[];
      Future<void> post(String id) async {
        final reply = await offer(id);
        expect(reply['state'], 'waiting');
        replies.add(id);
      }

      final first = post(ids.first);
      await _until(() => disk.writes.isNotEmpty);
      final group = Future.wait(ids.skip(1).take(3).map(post));
      final queue = receiver.settings['transfers'] as List;
      await _until(() => queue.length == 4);
      expect(replies, isEmpty);
      expect(disk.writes.first.$1['transfers'], hasLength(1));
      disk.writes.first.$2.complete();
      await first;
      await _until(() => disk.writes.length == 2);
      expect(replies, [ids.first]);
      final second = disk.writes[1];
      expect(
        (second.$1['transfers'] as List).map((t) => t['receipt']),
        unorderedEquals(ids.take(4)),
      );
      final last = post(ids.last);
      await _until(() => queue.length == 5);
      second.$2.complete();
      await group;
      await _until(() => disk.writes.length == 3);
      expect(replies, unorderedEquals(ids.take(4)));
      expect(disk.writes.last.$1['transfers'], hasLength(5));
      disk.resume();
      await last;
      receiver.versions.complete();
      await _until(() => receiver.completed.length == 5);
      expect(receiver.completed, unorderedEquals(ids));
    },
  );

  test(
    'a failed terminal save cannot be bypassed by retries or replays',
    () async {
      final id = randomKey();
      await offer(id);
      disk.rejectFinal = true;
      receiver.versions.complete();
      await _until(() => disk.rejected > 0);
      await expectLater(offer(id), throwsFormatException);
      final before = disk.rejected;
      await _until(() => disk.rejected > before);
      expect(receiver.completed, isEmpty);
      disk.rejectFinal = false;
      await _until(() => receiver.completed.isNotEmpty);
      expect(receiver.completed, [id]);
      expect(
        disk.saved.any(
          (s) =>
              s['outbox']?['receipt/${sender.id}/$id']?['data']?['state'] ==
              'complete',
        ),
        isTrue,
      );
    },
  );
}
