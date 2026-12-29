// Run with "dart run tool/stress_history.dart [message count]".
// Only a new disposable chat store is used. No live app or paired peers needed.
import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:sync_everything/engine/chat_store.dart';
import 'package:sync_everything/engine/storage.dart' show Json;

String _key(int n) => n.toRadixString(16).padLeft(64, '0');

void _expect(bool condition, String message) {
  if (!condition) throw StateError(message);
}

Future<void> _measure(
  String name,
  FutureOr<void> Function() run, {
  int count = 1,
}) async {
  final times = <int>[];
  for (var i = 0; i < count; i++) {
    final watch = Stopwatch()..start();
    await run();
    times.add(watch.elapsedMicroseconds);
  }
  times.sort();
  String ms(int value) => (value / 1000).toStringAsFixed(2);
  stdout.writeln(
    '${name.padRight(27)} median ${ms(times[count ~/ 2])} ms  '
    'max ${ms(times.last)} ms  n=$count',
  );
}

Future<void> main(List<String> arguments) async {
  final count = arguments.isEmpty ? 100000 : int.parse(arguments.single);
  if (count < 10000 || count > 2000000 || count % 1000 != 0) {
    throw ArgumentError('Use a multiple of 1000 in 10000..2000000.');
  }
  final root = await Directory.systemTemp.createTemp('hard-chat-history-');
  final store = ChatStore(root);
  final peers = List.generate(16, (i) => _key(i + 1));
  final allowed = peers.toSet();
  final main = peers.first;
  final self = peers.last;
  const date = 1740000000000;
  String device(int i) => i.isEven ? main : peers[1 + (i ~/ 2 % 15)];
  String id(int i) => _key(10000000 + i);
  const extensions = ['jpg', 'mp4', 'pdf', 'py', 'zip', 'docx', 'gif'];
  Json message(int i) {
    final file = i % 5 == 0;
    final mine = i % 4 > 1;
    final name = '项目资料_$i.${extensions[(i ~/ 5) % extensions.length]}';
    final note = i == 2
        ? '早期记录 星河磁轨'
        : i % 111 == 0
        ? '资料 https://example.org/project/$i'
        : '项目进度报告 $i  已同步归档，待设计部确认。预算 50%_Test 🎉';
    return {
      'id': id(i),
      'peer': device(i),
      'at': date + i,
      'mine': mine,
      'read': mine,
      'kind': file ? 'file' : 'text',
      'state': file
          ? 'complete'
          : mine
          ? 'sent'
          : 'received',
      if (file) ...{
        'name': name,
        'size': 10000 + i,
        'time': date + i,
      } else
        'text': note,
    };
  }

  try {
    stdout.writeln(
      '$count messages, ${count ~/ 5} attachment records, 16 conversations',
    );
    await store.open();
    await _measure('seed batches of 100', () {
      for (var start = 0; start < count; start += 100) {
        store.putBatch(Iterable.generate(100, (i) => message(start + i)));
      }
    });
    for (var i = 0; i < count; i += 1000) {
      store.setFavorite(main, id(i), true);
      store.markUsed(main, id(i), date + i);
    }
    store.close();
    final size = await File(p.join(root.path, 'messages.sqlite')).length();
    stdout.writeln('Database ${(size / 1048576).toStringAsFixed(2)} MiB');
    await _measure('reopen', store.open);
    await _measure('summaries with unread', () {
      final rows = store.summaries();
      _expect(rows.length == 16, 'wrong number of peers');
      _expect(
        rows.singleWhere((m) => m['peer'] == main)['unread'] == count ~/ 4,
        'wrong unread count',
      );
    }, count: 20);
    await _measure('latest page', () {
      final rows = store.list(main);
      _expect(rows.length == 100 && rows.last['id'] == id(count - 2), 'page');
    }, count: 30);
    await _measure('old page', () {
      final rows = store.list(main, before: id(200));
      _expect(rows.length == 100 && rows.first['id'] == id(0), 'old page');
    }, count: 30);
    await _measure('all pages in one chat', () {
      String? before;
      var expected = count - 2;
      while (true) {
        final rows = store.list(main, before: before);
        if (rows.isEmpty) break;
        for (final m in rows.reversed) {
          _expect(m['id'] == id(expected), 'missing or duplicated row');
          expected -= 2;
        }
        before = rows.first['id'];
      }
      _expect(expected == -2, 'missing early pages');
    });
    Future<void> check(
      String label,
      Json filters,
      int expected, {
      int samples = 5,
    }) async {
      await _measure(label, () async {
        final page = await store.search(filters, allowed);
        final rows = page['messages'] as List;
        _expect(
          rows.length == expected,
          '$label unexpected number of results ${rows.length}',
        );
        if (expected == 1) {
          _expect(rows.single['id'] == id(2), '$label wrong match');
        }
      }, count: samples);
    }

    await check('global first page', {}, 40);
    await check('global popular query', {'query': '项目进度'}, 40);
    await check('global sparse query', {'query': '星河磁轨'}, 1);
    await check('global absent query', {'query': '从未出现的术语'}, 0);
    await check('global unicode absent', {'query': 'CAFÉ'}, 0, samples: 3);
    await check('single chat sparse', {'device': main, 'query': '星河磁轨'}, 1);
    await check('single character', {'query': '项'}, 40);
    await check('global files', {'category': 'files'}, 40);
    await check('global image', {'category': 'image'}, 40);
    await check('global image absent', {
      'category': 'image',
      'query': '从未出现的文件',
    }, 0);
    await check('global links', {'category': 'links'}, 40, samples: 3);
    final limit = (count ~/ 1000).clamp(1, 40);
    await check('global favorite', {'category': 'favorites'}, limit);
    await check('global recent', {'category': 'recent'}, limit);
    await _measure('mark main chat read', () => store.read(main));
    _expect(
      store.summaries().singleWhere((m) => m['peer'] == main)['unread'] == 0,
      'read',
    );
    await _measure('delete 100 messages', () async {
      await store.eraseMessages(main, self, [
        for (var i = 0; i < 200; i += 2) id(i),
      ]);
    });
    await check('deleted sparse query', {'query': '星河磁轨'}, 0, samples: 1);
    // Compare the same messages when distributed across the history vs.
    // inserted consecutively. Start each deletion with an empty test WAL.
    // Only this throwaway database is checkpointed.
    final path = p.join(root.path, 'messages.sqlite');
    final db = sqlite3.open(path);
    try {
      final pageSize = db.select('PRAGMA page_size').single['page_size'] as int;
      final secondary = peers[2];
      final secondaryRows = store.list(secondary, limit: count);
      _expect(secondaryRows.every((r) => r['kind'] == 'text'), 'fixture');
      Future<void> erase(String label) async {
        final empty = db.select('PRAGMA wal_checkpoint(TRUNCATE)').single;
        _expect(empty['busy'] == 0, 'temporary DB checkpoint failed');
        final watch = Stopwatch()..start();
        final operation = store.eraseConversation(secondary, self);
        final synchronous = watch.elapsedMicroseconds;
        await operation;
        final elapsed = watch.elapsedMicroseconds;
        final frames = (File('$path-wal').lengthSync() - 32) ~/ (pageSize + 24);
        stdout.writeln(
          'Delete $label ${secondaryRows.length} texts: '
          'synchronous ${(synchronous / 1000).toStringAsFixed(2)} ms, '
          'total ${(elapsed / 1000).toStringAsFixed(2)} ms, '
          '$frames WAL frames, $pageSize bytes/page',
        );
        _expect(
          store.list(secondary).isEmpty && store.summaries().length == 15,
          'delete conversation',
        );
      }

      await erase('interleaved');
      store.putBatch(secondaryRows);
      await erase('contiguous');
    } finally {
      db.close();
    }
    stdout.writeln(
      'PASS, current RSS ${(ProcessInfo.currentRss / 1048576).toStringAsFixed(2)} MiB',
    );
  } finally {
    store.close();
    await root.delete(recursive: true);
  }
}
