import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/storage.dart';

void main() {
  late Directory box, root;
  late Share share;
  late int changes;
  final owner = randomKey(), key = randomKey();
  const current = [1, 2, 3], next = [4, 5, 6, 7, 8];
  const name = '日记.txt';
  const time = 1704022190000;
  const folder = <String, dynamic>{
    'dir': true,
    'size': 0,
    'time': time,
    'hash': '',
  };
  Json version(List<int> value) => {
    'dir': false,
    'size': value.length,
    'time': time,
    'hash': sha256.convert(value).toString(),
  };
  File file([String path = name]) => File(p.join(root.path, path));
  Future<Json> apply(
    String action, {
    String path = name,
    String? task,
    Json? expected,
    Json? source,
    int offset = 0,
    Stream<List<int>>? data,
    void Function()? check,
  }) => applySyncChange(
    share,
    path,
    action: action,
    owner: owner,
    key: task ?? key,
    guard: check ?? () {},
    expected: expected,
    source: source,
    bytes: data,
    offset: offset,
  );
  Future<List<List<int>>> backups() =>
      Directory(p.join(root.path, '.syncdesk-trash'))
          .list(recursive: true, followLinks: false)
          .where((e) => e is File)
          .asyncMap((e) => (e as File).readAsBytes())
          .toList();
  Share open() => Share(root, onChange: () => changes++);
  setUp(() async {
    box = await Directory.systemTemp.createTemp('syncdesk-sync-apply-');
    root = await Directory(p.join(box.path, 'share')).create();
    changes = 0;
    share = open();
  });
  tearDown(() async {
    final path = await box.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), path) &&
        p.basename(path).startsWith('syncdesk-sync-apply-')) {
      await box.delete(recursive: true);
    }
  });

  test(
    'resume after process restart keeps original visible until verified publication',
    () async {
      await file().writeAsBytes(current);
      final before = version(current), after = version(next);
      Stream<List<int>> interrupted() async* {
        yield next.sublist(0, 2);
        throw const SocketException('link lost');
      }

      await expectLater(
        apply('write', expected: before, source: after, data: interrupted()),
        throwsA(isA<SocketException>()),
      );
      expect(await file().readAsBytes(), current);
      expect(changes, 0);
      share = open();
      expect(await apply('offset', expected: before, source: after), {
        'offset': 2,
      });
      await apply(
        'write',
        expected: before,
        source: after,
        offset: 2,
        data: Stream.value(next.sublist(2)),
      );
      expect(await file().readAsBytes(), next);
      expect((await file().lastModified()).millisecondsSinceEpoch, time);
      expect(await backups(), [current]);
      expect(changes, 1);
      expect((await share.list('')).single['path'], name);
    },
  );

  test(
    'concurrent edits with identical size and restored mtime block replacement and deletion',
    () async {
      final before = version(current);
      final original = await file().writeAsBytes(current);
      await original.setLastModified(DateTime.fromMillisecondsSinceEpoch(time));
      const concurrent = [8, 9, 0];
      Stream<List<int>> upload() async* {
        yield next;
        await original.writeAsBytes(concurrent);
        await original.setLastModified(
          DateTime.fromMillisecondsSinceEpoch(time),
        );
      }

      await expectLater(
        apply('write', expected: before, source: version(next), data: upload()),
        throwsFormatException,
      );
      await expectLater(
        apply('trash', expected: before),
        throwsFormatException,
      );
      expect(await original.readAsBytes(), concurrent);
      await apply('cancel');
      expect(await backups(), isEmpty);
      expect(changes, 0);
    },
  );

  test(
    'new destination created during transfer is not overwritten and complete stage can resume',
    () async {
      Stream<List<int>> upload() async* {
        yield next;
        await file().writeAsBytes(current);
      }

      final after = version(next);
      await expectLater(
        apply('write', source: after, data: upload()),
        throwsFormatException,
      );
      expect(await file().readAsBytes(), current);
      await file().delete();
      share = open();
      expect(await apply('offset', source: after), {'offset': next.length});
      expect(await file().exists(), false);
      await apply(
        'write',
        source: after,
        offset: next.length,
        data: const Stream.empty(),
      );
      expect(await file().readAsBytes(), next);
    },
  );

  test(
    'directory creation and trash require exact paths, never trash a non-empty directory',
    () async {
      const dir = '子目录', child = '子目录/空文件';
      await apply('mkdir', path: dir);
      await expectLater(apply('mkdir', path: dir), throwsFormatException);
      await apply(
        'write',
        path: child,
        source: version([]),
        data: const Stream.empty(),
      );
      await expectLater(
        apply('trash', path: dir, expected: folder),
        throwsFormatException,
      );
      expect(await file(child).exists(), true);
      await apply('trash', path: child, expected: version([]));
      await apply('trash', path: dir, expected: folder);
      expect(await backups(), [[]]);
      expect(await share.list(''), isEmpty);
      expect(changes, 4);
    },
  );

  test(
    'a broken digest, revoked guard, reserved paths and links cannot publish',
    () async {
      final after = version(next);
      await expectLater(
        apply('write', source: after, data: Stream.value([1, 1, 1, 1, 1])),
        throwsFormatException,
      );
      expect(await apply('offset', source: after), {'offset': 0});
      var revoked = false;
      Stream<List<int>> upload() async* {
        yield next;
        revoked = true;
      }

      await expectLater(
        apply(
          'write',
          source: after,
          data: upload(),
          check: () {
            if (revoked) throw const FormatException('revoked');
          },
        ),
        throwsFormatException,
      );
      expect(await share.list(''), isEmpty);
      await apply('cancel');
      for (final bad in [
        '',
        '.',
        '../other',
        'x/../escaped',
        '.syncdesk-trash/file',
        'a:ads',
        '/x',
        r'a\b',
      ]) {
        await expectLater(apply('mkdir', path: bad), throwsFormatException);
      }
      final other = await Directory(p.join(box.path, 'sibling')).create();
      final link = await Link(file('linked').path).create(other.path);
      try {
        await expectLater(
          apply('mkdir', path: 'linked/surprise'),
          throwsFormatException,
        );
        expect(await other.list().isEmpty, isTrue);
      } finally {
        await link.delete();
      }
      expect(changes, 0);
    },
  );

  test(
    'a stalled write locks the path and key, cancellation is isolated and releases the lock',
    () async {
      final listening = Completer<void>();
      final data = StreamController<List<int>>(
        onListen: () => listening.complete(),
      );
      final source = version(next);
      final running = expectLater(
        apply('write', source: source, data: data.stream),
        throwsFormatException,
      );
      await listening.future;
      await expectLater(
        apply('offset', source: source, path: 'other'),
        throwsA(isA<ResumeBusy>()),
      );
      await expectLater(
        apply('offset', source: source, task: randomKey()),
        throwsA(isA<ResumeBusy>()),
      );
      await expectLater(
        share.write(name, Stream.value(next), next.length),
        throwsA(isA<ResumeBusy>()),
      );
      await apply('cancel').timeout(const Duration(seconds: 3));
      await running;
      await data.close();
      expect(await apply('offset', source: source), {'offset': 0});
      expect(await file().exists(), isFalse);
    },
  );
}
