import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

// Pause after enumeration and before publishing the first directory, without
// relying on disk speed or a large file to keep the transfer in flight.
class _CopyDesk extends Desk {
  _CopyDesk(super.native) : super(testing: true, port: 0);

  final ready = Completer<void>();
  final resume = Completer<void>();
  bool hold = true;
  List<Json> get tasks => List<Json>.from(settings['transfers'] ?? []);

  @override
  Future<void> persist() async {
    await super.persist();
    if (hold && tasks.any((t) => t['manifest'] != null)) {
      if (!ready.isCompleted) ready.complete();
      await resume.future;
    }
  }

  void release() {
    hold = false;
    if (!resume.isCompleted) resume.complete();
  }

  Future<void> completed({bool allowQueue = false}) async {
    final clock = Stopwatch()..start();
    while (tasks.any((t) => t['state'] != 'complete')) {
      for (final task in tasks) {
        expect(
          task['state'],
          isIn(['running', 'complete', if (allowQueue) 'waiting']),
          reason: '$task',
        );
      }
      if (clock.elapsed > const Duration(seconds: 8)) fail('Stalled: $tasks');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }
}

void main() {
  late Directory sandbox, root;
  late _CopyDesk pc;
  String? saved;
  List<String>? selection;

  Future<dynamic> native(String op, Json args) async {
    switch (op) {
      case 'info':
        return {'platform': 'Windows', 'name': 'PC', 'root': root.path};
      case 'usb':
        return <String>[];
      case 'load':
        return saved;
      case 'save':
        saved = args['data'];
        return null;
      case 'claimDrop':
        final files = selection!;
        selection = null;
        return files;
      default:
        throw UnsupportedError(op);
    }
  }

  setUp(() async {
    saved = null;
    sandbox = await Directory.systemTemp.createTemp('syncdesk-local-copy-');
    root = Directory(p.join(sandbox.path, 'shared'));
    pc = _CopyDesk(native);
    await pc.start();
  });

  tearDown(() async {
    pc.release();
    await pc.stop();
    final path = await sandbox.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), path) &&
        p.basename(path).startsWith('syncdesk-local-copy-')) {
      await sandbox.delete(recursive: true);
    }
  });

  Future<void> switchToMissingUsb() async {
    await pc.call('network', {'wired': true});
    expect(pc.server, isNull);
    expect(pc.warning, contains('USB'));
  }

  Future<Json> makeSource() async {
    final dir = await Directory(p.join(root.path, 'source')).create();
    await File(p.join(dir.path, 'note.txt')).writeAsString('local');
    final item = (await pc.entries(pc.id, '')).single;
    await Directory(p.join(root.path, 'dest')).create();
    return {'device': pc.id, ...item};
  }

  test(
    'switching to unavailable USB leaves a running tab copy alone',
    () async {
      final item = await makeSource();
      await pc.call('dropTransfer', {
        'items': [item],
        'folder': 'dest',
        'to': pc.id,
      });
      await pc.ready.future.timeout(const Duration(seconds: 5));
      pc.hold = false;
      await switchToMissingUsb();
      pc.release();
      await pc.completed();
      expect(pc.tasks.single['state'], 'complete');
      expect(
        await File(
          p.join(root.path, 'dest', 'source', 'note.txt'),
        ).readAsString(),
        'local',
      );
    },
  );

  test(
    'restart without a listener resumes local copy and Explorer queue',
    () async {
      final item = await makeSource();
      await switchToMissingUsb();
      selection = [];
      for (var i = 0; i < 5; i++) {
        final dir = await Directory(p.join(sandbox.path, 'folder$i')).create();
        await File(p.join(dir.path, 'part.txt')).writeAsString('$i');
        selection!.add(dir.path);
      }
      await pc.call('dropTransfer', {
        'token': '6fac4497-3a13-4070-b98e-2b10285e0423',
        'to': pc.id,
      });
      await pc.ready.future.timeout(const Duration(seconds: 5));
      expect(pc.tasks.where((t) => t['state'] == 'waiting'), hasLength(2));
      pc.hold = false;
      await pc.call('transfer', {...item, 'folder': 'dest'});
      final stopping = pc.stop();
      pc.release();
      await stopping;

      pc = _CopyDesk(native)..release();
      await pc.start();
      expect(pc.server, isNull);
      expect(pc.tasks, hasLength(6));
      await pc.completed(allowQueue: true);
      expect(pc.settings['dropOrigins'], isEmpty);
      for (var i = 0; i < 5; i++) {
        expect(
          await File(p.join(root.path, 'folder$i', 'part.txt')).readAsString(),
          '$i',
        );
      }
      expect(
        await File(
          p.join(root.path, 'dest', 'source', 'note.txt'),
        ).readAsString(),
        'local',
      );
    },
  );
}
