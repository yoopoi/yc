// dart run tool/stress_files.dart [file count] [timeout seconds] [chat|draft]
// Isolated, temporary storage. Both TLS endpoints only bind to loopback.
// This benchmark counts settings snapshots in memory (no OS key-store latency).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

class _Endpoint extends Desk {
  _Endpoint(super.native) : super(testing: true, port: 0);
  int completed = 0, offers = 0, inFlight = 0, peak = 0;
  final seen = <String>{};
  @override
  Future<Json> remote(String key, String op, [Json? args]) async {
    final value = await super.remote(key, op, args);
    if (op == 'offer') offers++;
    if (op == 'receipt' &&
        args?['state'] == 'complete' &&
        seen.add(args!['key'])) {
      completed++;
    }
    return value;
  }

  @override
  Future<void> servePeer(HttpRequest q, String key, bool writable) async {
    final download = q.uri.path == '/file' && q.method == 'GET';
    if (download) peak = max(peak, ++inFlight);
    try {
      await super.servePeer(q, key, writable);
    } finally {
      if (download) inFlight--;
    }
  }
}

class _Node {
  _Node(this.root, this.name);
  final String name;
  final Directory root;
  String get chat => p.join(root.path, name, 'Chats');
  String get share => p.join(root.path, name, 'Shared');
  String? saved;
  int writes = 0, settingsChars = 0;
  late _Endpoint desk;
  List<Json> staged = [];
  String get id => desk.id;

  Future<void> start() async {
    desk = _Endpoint((op, args) async {
      switch (op) {
        case 'info':
          return {
            'name': name,
            'platform': name,
            'root': share,
            'chatRoot': chat,
          };
        case 'load':
          return saved;
        case 'save':
          saved = args['data'];
          settingsChars += saved!.length;
          writes++;
          return null;
        case 'stats':
          return <String, dynamic>{};
        case 'interfaces':
          return <Json>[];
        case 'import':
          for (final f in staged) {
            await File(
              p.join(share, f['name']),
            ).copy(p.join(args['dir'], f['name']));
          }
          return staged.length;
        default:
          throw UnsupportedError(op);
      }
    });
    await desk.start();
  }

  Future<void> enqueue(_Node peer, List<Json> files, String mode) async {
    for (int i = 0; i < files.length; i += 40) {
      staged = files.skip(i).take(40).toList();
      final target = {'device': peer.id};
      if (mode == 'draft') {
        final draft = await desk.call('chatDraftAdd', {
          ...target,
          'source': 'picker',
        });
        // The OS may enumerate picker copies in any order. Exercise the
        // explicit token order supplied by the composer.
        final tokens = {for (final f in draft['items']) f['name']: f['token']};
        await desk.call('chatDraftSend', {
          ...target,
          'tokens': [for (final f in staged) tokens[f['name']]],
        });
      } else {
        await desk.call('chatSend', {...target, 'items': staged});
      }
    }
  }

  Future<void> verifyHistory(_Node peer, List<Json> files) async {
    String? before;
    var remaining = files.length;
    while (true) {
      final page = await desk.call('chatList', {
        'device': peer.id,
        'before': ?before,
      });
      final messages = List<Json>.from(page['messages']);
      if (messages.isEmpty) break;
      for (final row in messages.reversed) {
        if (remaining == 0 ||
            row['state'] != 'complete' ||
            row['name'] != files[--remaining]['name']) {
          throw StateError(
            'Unexpected attachment order or state at ${row['name']}',
          );
        }
      }
      before = messages.first['id'];
    }
    if (remaining != 0) {
      throw StateError('Missing $remaining messages on $name');
    }
  }
}

String _body(int i) => '硬传-$i-${'abcdef' * (128 + i % 50)}';

Future<void> main(List<String> args) async {
  final count = args.isEmpty ? 1000 : int.parse(args.first);
  final timeout = args.length < 2 ? 240 : int.parse(args[1]);
  final mode = args.length < 3 ? 'chat' : args[2];
  if (!{'chat', 'draft'}.contains(mode) ||
      count < 1 ||
      count > 10000 ||
      timeout < 1) {
    throw ArgumentError(
      'Expected 1..10000 files, positive timeout, chat or draft',
    );
  }
  final root = await Directory.systemTemp.createTemp('syncdesk-file-stress-');
  final a = _Node(root, 'Windows'), b = _Node(root, 'Android');
  await Future.wait([a.start(), b.start()]);
  final watch = Stopwatch()..start();
  var last = 0, maxGap = 0, peakRss = 0;
  final sample = Timer.periodic(const Duration(milliseconds: 25), (_) {
    final current = watch.elapsedMilliseconds;
    maxGap = max(maxGap, current - last);
    last = current;
    peakRss = max(peakRss, ProcessInfo.currentRss);
  });
  try {
    a.desk.notice(b.desk.hello, '127.0.0.1');
    await a.desk.pair(b.id, b.desk.issuePin(a.id));
    await a.desk.setActive(false);
    final files = <Json>[];
    for (var i = 0; i < count; i++) {
      final name = '测试-$i.bin';
      final file = await File(p.join(a.share, name)).writeAsString(_body(i));
      final stat = await file.stat();
      files.add({
        'name': name,
        'path': name,
        'time': stat.modified.millisecondsSinceEpoch,
        'dir': false,
        'size': stat.size,
      });
    }
    final start = watch.elapsedMilliseconds;
    await a.enqueue(b, files, mode);
    final queued = watch.elapsedMilliseconds - start;
    if (b.desk.completed != 0) throw StateError('Sent while offline');
    stdout.writeln(
      'queued=$count mode=$mode ms=$queued saves=${a.writes} chars=${a.settingsChars}',
    );
    final oldId = a.id;
    await a.desk.stop();
    await a.start();
    if (oldId != a.id) throw StateError('Sender identity changed');
    a.desk.notice(b.desk.hello, '127.0.0.1');
    b.desk.notice(a.desk.hello, '127.0.0.1');
    await Future.wait([a.desk.check(b.id), b.desk.check(a.id)]);
    final elapsed = Stopwatch()..start();
    var log = 0;
    while (b.desk.completed < count && elapsed.elapsed.inSeconds < timeout) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (elapsed.elapsed.inSeconds >= log + 5) {
        log = elapsed.elapsed.inSeconds;
        stdout.writeln(
          'after ${log}s offers=${a.desk.offers} complete=${b.desk.completed}',
        );
      }
    }
    stdout.writeln(
      jsonEncode({
        'mode': mode,
        'files': count,
        'queuedMs': queued,
        'deliveryMs': elapsed.elapsedMilliseconds,
        'offers': a.desk.offers,
        'complete': b.desk.completed,
        'maxParallelGET': a.desk.peak,
        'saves': a.writes + b.writes,
        'snapshotChars': a.settingsChars + b.settingsChars,
        'peakRssMiB': peakRss >> 20,
        'maxEventLoopGapMs': maxGap,
      }),
    );
    if (b.desk.completed != count) throw TimeoutException('Incomplete queue');
    final seen = <String>{};
    await for (final entity in Directory(
      p.join(b.chat, 'Files', a.id),
    ).list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      final index = int.parse(p.basenameWithoutExtension(name).split('-').last);
      if (index < 0 ||
          index >= count ||
          !seen.add(name) ||
          await entity.readAsString() != _body(index)) {
        throw StateError('Invalid file $name');
      }
    }
    if (seen.length != count) throw StateError('Missing attachments');
    if (a.desk.peak > 3) throw StateError('Unbounded downloads');
    await Future.wait([a.verifyHistory(b, files), b.verifyHistory(a, files)]);
    stdout.writeln(
      'PASS verified ${seen.length} unique files byte for byte and both histories',
    );
  } finally {
    sample.cancel();
    await Future.wait([a.desk.stop(), b.desk.stop()]);
    final target = await root.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), target) &&
        p.basename(target).startsWith('syncdesk-file-stress-')) {
      await root.delete(recursive: true);
    }
  }
}
