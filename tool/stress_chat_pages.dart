// dart run tool/stress_chat_pages.dart [transfer count]
// Isolated SQLite + synthetic active transfer states, no payload transfer.
// The matching files are deliberately at the end of the queue.
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/chat_store.dart';
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

String _id(int i) => i.toRadixString(16).padLeft(64, '0');

Future<void> _measure(String title, Future<void> Function() operation) async {
  final samples = <int>[];
  for (var round = 0; round < 25; round++) {
    final timer = Stopwatch()..start();
    await operation();
    if (round >= 5) samples.add(timer.elapsedMicroseconds);
  }
  samples.sort();
  stdout.writeln(
    '$title p50=${samples[9] / 1000} ms p95=${samples[18] / 1000} ms',
  );
}

Future<void> main(List<String> args) async {
  final count = args.isEmpty ? 20000 : int.parse(args.single);
  if (count < 100 || count > 100000) throw ArgumentError('Use 100..100000');
  final root = await Directory.systemTemp.createTemp('hardchat-pages-');
  final chat = Directory(p.join(root.path, 'Chats'));
  final db = ChatStore(chat);
  final peer = _id(1000000);
  final desk = Desk(
    (op, args) async => switch (op) {
      'info' => {
        'platform': 'Windows',
        'name': 'pressure',
        'chatRoot': chat.path,
        'root': p.join(root.path, 'share'),
      },
      'stats' => <String, dynamic>{},
      _ => null,
    },
    port: 0,
    testing: true,
  );
  try {
    await desk.start(activate: false);
    desk.trusted[peer] = {'name': 'test phone', 'platform': 'Android'};
    desk.peers[peer] = {
      'id': peer,
      'name': 'test phone',
      'online': false,
      'platform': 'Android',
    };
    await db.open();
    db.putBatch([
      for (var i = 99; i >= 0; i--)
        {
          'id': _id(i),
          'peer': peer,
          'name': '图纸-$i.png',
          'kind': 'file',
          'at': 10000 - i,
          'mine': i.isEven,
          'state': 'waiting',
          'read': true,
          'size': 1024,
        },
    ]);
    final tasks = desk.settings['transfers'] as List<Json>;
    for (var i = count - 1; i >= 0; i--) {
      final mine = i.isEven;
      tasks.add({
        'chat': true,
        'from': mine ? desk.id : peer,
        'to': mine ? peer : desk.id,
        'key': _id(mine ? i : i + count),
        if (!mine) 'receipt': _id(i),
        'batch': _id(i ~/ 40),
        'outgoing': mine,
        'state': 'running',
        'done': i % 1024,
        'speed': 100,
        'total': 1024,
        'at': 10000 + i,
        'name': '图纸-$i.png',
        'accepted': true,
      });
    }
    // Same message ID from a different device must never override progress.
    tasks.insert(0, {...tasks.last, 'to': _id(1000001), 'done': 999});
    stdout.writeln(
      'Active tasks ${tasks.length} · 100 mixed file rows · 20 measured rounds',
    );
    await _measure('chatList', () async {
      final rows =
          (await desk.call('chatList', {'device': peer}))['messages'] as List;
      if (rows.length != 100) throw StateError('lost messages');
      for (final row in rows) {
        final i = int.parse(row['id'], radix: 16);
        if (row['done'] != i || row['state'] != 'running') {
          throw StateError('incorrect transfer for $i');
        }
      }
    });
    await _measure('state', () async {
      final state = await desk.snapshot();
      if (state['tasks'].length != tasks.length) throw StateError('lost tasks');
    });
    final window = {
      'chatPeer': peer,
      'messageIds': [for (var i = 0; i < 100; i++) _id(i)],
    };
    await _measure('state for chat', () async {
      final state = await desk.call('state', window);
      if (state['tasks'].length != 100) {
        throw StateError('incorrect progress window');
      }
    });
    tasks.clear();
  } finally {
    db.close();
    await desk.stop();
    await root.delete(recursive: true);
  }
}
