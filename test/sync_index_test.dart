import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/storage.dart';
import 'package:sync_everything/engine/sync_index.dart';

void main() {
  late SyncIndex index;
  late Share share;
  late Directory box;
  late List<String> reads;
  File file(String key) => File(p.join(box.path, key));
  Directory dir(String key) => Directory(p.join(box.path, key));
  String hash(String data) => sha256.convert(utf8.encode(data)).toString();
  Future<Json> scan({Json? after, bool force = false, String path = 'main'}) =>
      index.scan(share, path, cursor: after?['cursor'], force: force);
  Map<String, Json> items(Json result) => {
    for (final item in result['entries'] ?? result['upserts'])
      item['path']: item,
  };

  setUp(() async {
    box = await Directory.systemTemp.createTemp('syncdesk-index-');
    await dir('main/sub').create(recursive: true);
    share = Share(box);
    reads = [];
    index = SyncIndex(
      digest: (path) {
        reads.add(p.basename(path));
        return fileSha256(path);
      },
    );
  });
  tearDown(() async {
    index.clear();
    final root = await Directory.systemTemp.resolveSymbolicLinks();
    final target = await box.resolveSymbolicLinks();
    if (p.isWithin(root, target) &&
        p.basename(target).startsWith('syncdesk-index-')) {
      await box.delete(recursive: true);
    }
  });

  test(
    'relative paths, empty folders and hashes exclude internal work areas',
    () async {
      await dir('main/.syncdesk-resume').create();
      await file('main/.syncdesk-resume/secret').writeAsString('hidden');
      await file('main/.syncdesk-backup.part').writeAsString('partial');
      await file('main/名字.txt').writeAsString('内容');
      await file('main/empty').create();
      await file('outside').writeAsString('unrelated');
      final result = await scan();
      final current = items(result);
      expect(current.keys, unorderedEquals(['sub', '名字.txt', 'empty']));
      expect(current['sub']?['hash'], '');
      expect(current['sub']?['dir'], true);
      expect(current['名字.txt']?['size'], 6);
      expect(current['名字.txt']?['hash'], hash('内容'));
      expect(current['empty']?['hash'], hash(''));
      expect(reads, hasLength(2));
      current['empty']!['hash'] = 'mutated';
      expect(items(await scan())['empty']?['hash'], hash(''));
      expect(
        items(await scan(path: '', after: result)).keys,
        contains('main/名字.txt'),
      );
    },
  );

  test(
    'concurrent readers share one scan, idle polling does not rehash files',
    () async {
      await file('main/sub/f').writeAsString('same');
      await file('main/untouched').writeAsString('still here');
      final scans = await Future.wait(List.generate(6, (_) => scan()));
      final first = scans.first;
      expect(scans.map((item) => item['cursor']).toSet(), hasLength(1));
      for (var i = 0; i < 5; i++) {
        final result = await scan(after: first);
        expect(result['upserts'], isEmpty);
        expect(result['removed'], isEmpty);
      }
      expect(reads, hasLength(2));
      await file('main/sub/f').writeAsString('different');
      index.invalidate(share, 'main/sub/f');
      final modified = items(await scan(after: first));
      expect(modified['sub/f']?['hash'], hash('different'));
      expect(reads.where((key) => key == 'untouched'), hasLength(1));
    },
  );

  test(
    'recursive events detect content writes even when size and mtime are restored',
    () async {
      final f = await file('main/sub/version').writeAsString('one');
      final stamp = await f.lastModified();
      final before = await scan();
      await f.writeAsString('two', flush: true);
      await f.setLastModified(stamp);
      Map<String, Json> changed = {};
      for (var i = 0; i < 50; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        changed = items(await scan(after: before));
        if (changed.containsKey('sub/version')) break;
      }
      expect(changed['sub/version']?['hash'], hash('two'));
      expect(
        changed['sub/version']?['time'],
        items(before)['sub/version']!['time'],
      );
    },
    skip: !FileSystemEntity.isWatchSupported,
  );

  test(
    'renames report both sides, deletions merge for a delayed cursor and clear expires it',
    () async {
      await file('main/sub/first').writeAsString('x');
      final start = await scan();
      await dir('main/sub').rename(dir('main/new').path);
      index.invalidate(share, 'main');
      final mid = await scan(after: start);
      expect(mid['removed'], unorderedEquals(['sub', 'sub/first']));
      expect(items(mid).keys, unorderedEquals(['new', 'new/first']));
      await file('main/new/first').delete();
      index.invalidate(share, 'main/new/first');
      final late = await scan(after: start);
      expect(items(late).keys, ['new']);
      expect(late['removed'], containsAll(['sub', 'sub/first', 'new/first']));
      expect((await scan(after: mid))['removed'], ['new/first']);
      index.clear();
      final resumed = await scan(after: mid);
      expect(resumed['cursor'], isNot(mid['cursor']));
      expect(resumed['entries'], isNotNull);
      expect(items(resumed).keys, ['new']);
    },
  );

  test(
    'without watch support an explicit check rehashes same-metadata replacements',
    () async {
      await IOOverrides.runZoned(() async {
        final f = await file('main/sub/old.txt').writeAsString('one');
        final stamp = await f.lastModified();
        final before = await scan();
        await f.writeAsString('two');
        await f.setLastModified(stamp);
        final checked = await scan(after: before, force: true);
        expect(items(checked)['sub/old.txt']?['hash'], hash('two'));
      }, fsWatchIsSupported: () => false);
    },
  );

  test(
    'scheduled reconciliation recovers missed nested events without hashing unchanged siblings',
    () async {
      await IOOverrides.runZoned(() async {
        final f = await file('main/sub/note').writeAsString('first');
        await file('main/sub/other').writeAsString('stay');
        final before = await scan();
        await f.writeAsString('changed');
        await Future<void>.delayed(const Duration(milliseconds: 3100));
        final diff = items(await scan(after: before));
        expect(diff['sub/note']?['hash'], hash('changed'));
        expect(reads.where((name) => name == 'other'), hasLength(1));
      }, fsWatchIsSupported: () => false);
    },
  );

  test(
    'a path deeper than 60 relative levels aborts instead of publishing an incomplete tree',
    () async {
      await dir(
        'main/${List.filled(61, 'd').join('/')}',
      ).create(recursive: true);
      await expectLater(
        scan(),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'reason',
            contains('60'),
          ),
        ),
      );
    },
  );

  test(
    'missing or inaccessible roots and invalid entries never become deletions',
    () async {
      final before = await scan();
      await dir('main').rename(dir('archived').path);
      await expectLater(scan(after: before), throwsFormatException);
      await expectLater(scan(path: '../archived'), throwsFormatException);
      await expectLater(scan(path: '.syncdesk-trash'), throwsFormatException);
      await dir('archived').rename(dir('main').path);
      await file('main/sub/restricted').writeAsString('private');
      index.clear();
      index = SyncIndex(
        digest: (_) => throw const FileSystemException('Permission denied'),
      );
      await expectLater(
        scan(after: before),
        throwsA(isA<FileSystemException>()),
      );
      await file('main/sub/restricted').delete();
      final after = await scan(after: before);
      expect(after['entries'], isNotNull);
      expect(after.containsKey('removed'), isFalse);
    },
  );

  test('linked subtrees are not indexed', () async {
    final target = await dir('outside').create();
    final alias = Link(p.join(box.path, 'main', 'alias'));
    await alias.create(target.path);
    try {
      await expectLater(scan(), throwsFormatException);
      expect(reads, isEmpty);
    } finally {
      await alias.delete();
    }
  });

  test(
    'a mutation during hashing or a suspended share cannot publish a snapshot',
    () async {
      final fileA = await file('main/a').writeAsString('first');
      index = SyncIndex(
        digest: (absolute) async {
          await fileA.writeAsString('replacement');
          return hash('first');
        },
      );
      await expectLater(scan(), throwsFormatException);
      final started = Completer<void>(), gate = Completer<void>();
      index = SyncIndex(
        digest: (absolute) async {
          started.complete();
          await gate.future;
          return hash('replacement');
        },
      );
      final pending = scan();
      await started.future;
      index.clear();
      gate.complete();
      await expectLater(pending, throwsFormatException);
    },
  );
}
