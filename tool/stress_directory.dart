// dart run tool/stress_directory.dart [file count]
// One real directory, watched through an authenticated loopback connection.
// Includes an event burst larger than the incremental journal's dirty-name cap.
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

Future<void> main(List<String> args) async {
  final count = args.isEmpty ? 10000 : int.parse(args.single);
  if (count < 1000 || count > 50000) throw ArgumentError('Use 1000..50000');
  final root = await Directory.systemTemp.createTemp('desk-list-stress-');
  Desk node(String name) => Desk(
    (op, args) async => switch (op) {
      'info' => {
        'root': p.join(root.path, name),
        'name': name,
        'platform': name,
      },
      'stats' => <String, dynamic>{},
      _ => null,
    },
    testing: true,
    port: 0,
  );
  final pc = node('Windows'), phone = node('Android');
  final dir = Directory(p.join(root.path, 'Windows'));
  File file(int i) => File(p.join(dir.path, '项目-$i.txt'));
  Future<Json> read([Json? prev]) =>
      phone.call(prev == null ? 'list' : 'delta', {
        'device': pc.id,
        'path': '',
        'watch': true,
        'shareId': pc.settings['shareId'],
        'cursor': ?prev?['cursor'],
      });
  try {
    await Future.wait([pc.start(), phone.start()]);
    phone.notice(pc.hello, '127.0.0.1');
    await phone.pair(pc.id, pc.issuePin(phone.id));
    final timer = Stopwatch()..start();
    for (int offset = 0; offset < count; offset += 16) {
      await Future.wait([
        for (int i = offset; i < offset + 16 && i < count; i++)
          file(i).writeAsString('test-$i'),
      ]);
    }
    stdout.writeln('created $count files in ${timer.elapsedMilliseconds} ms');
    timer.reset();
    final first = await read();
    if ((first['entries'] as List).length != count) {
      throw StateError('missing rows');
    }
    stdout.writeln('first remote listing ${timer.elapsedMilliseconds} ms');
    final samples = <int>[];
    for (int i = 0; i < 25; i++) {
      timer.reset();
      final next = await read(first);
      samples.add(timer.elapsedMicroseconds);
      if (next['cursor'] != first['cursor'] || next.containsKey('entries')) {
        throw StateError('changed while idle');
      }
    }
    samples.sort();
    stdout.writeln(
      'unchanged remote delta p50=${samples[12] / 1000} ms p95=${samples[23] / 1000} ms',
    );
    await file(100).writeAsString('changed-longer');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    timer.reset();
    var next = await read(first);
    if (next['upserts']?.single['size'] != 14) {
      throw StateError('missed single write');
    }
    stdout.writeln('single-file delta ${timer.elapsedMilliseconds} ms');
    for (int i = 0; i < 300; i++) {
      await file(i).delete();
      await file(i + 300).writeAsString('replacement-$i');
      await file(i + count).writeAsString('extra-$i');
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
    timer.reset();
    final burst = await read(next);
    final upserts = List<Json>.from(burst['upserts']);
    final changed = upserts.map((row) => row['name']).toSet();
    final removed = Set<String>.from(burst['removed']);
    if (changed.length != 600 || removed.length != 300) {
      throw StateError('wrong delta lengths');
    }
    for (int i = 0; i < 300; i++) {
      if (!changed.contains('项目-${i + 300}.txt') ||
          !changed.contains('项目-${i + count}.txt') ||
          !removed.contains('项目-$i.txt')) {
        throw StateError('missing change $i');
      }
    }
    stdout.writeln(
      'PASS 300 creates + 300 edits + 300 deletes in ${timer.elapsedMilliseconds} ms',
    );
  } finally {
    await Future.wait([pc.stop(), phone.stop()]);
    if (p.isWithin(
          await Directory.systemTemp.resolveSymbolicLinks(),
          await root.resolveSymbolicLinks(),
        ) &&
        p.basename(root.path).startsWith('desk-list-stress-')) {
      await root.delete(recursive: true);
    }
  }
}
