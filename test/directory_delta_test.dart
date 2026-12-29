import 'dart:async' show StreamController;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/storage.dart';

import 'drop_fixture.dart';

class _CountedShare extends Share {
  _CountedShare(super.root);
  int lists = 0, stats = 0;
  @override
  Future<List<Json>> list(String dir) {
    lists++;
    return super.list(dir);
  }

  @override
  Future<Json?> child(String dir, String name) {
    stats++;
    return super.child(dir, name);
  }
}

void main() {
  late Directory box;
  late DropNode pc, phone;

  setUp(() async {
    box = await Directory.systemTemp.createTemp('syncdesk-directory-');
    pc = DropNode(Directory(p.join(box.path, 'pc')), 'Windows');
    phone = DropNode(Directory(p.join(box.path, 'phone')), 'Android');
    await Future.wait([pc.start(), phone.start()]);
  });

  tearDown(() async {
    await Future.wait([pc.desk.stop(), phone.desk.stop()]);
    final root = await Directory.systemTemp.resolveSymbolicLinks();
    final target = await box.resolveSymbolicLinks();
    if (p.isWithin(root, target) &&
        p.basename(target).startsWith('syncdesk-directory-')) {
      await box.delete(recursive: true);
    }
  });

  Future<Json> view(
    DropNode client,
    DropNode source,
    String path, {
    Json? after,
    bool force = false,
  }) => client.desk.call(after == null ? 'list' : 'delta', {
    'device': source.id,
    'path': path,
    'watch': true,
    'shareId': after?['shareId'] ?? source.desk.settings['shareId'],
    'cursor': ?after?['cursor'],
    if (force) 'force': true,
  });

  List<String> paths(Json result, String key) => [
    for (final item in result[key]) item['path'] as String,
  ];

  test('polls reuse the index and a burst of writes reads one child', () async {
    final share = _CountedShare(pc.root);
    pc.desk.share = share;
    final file = await pc.file('a').writeAsString('abc');
    final events = StreamController<FileSystemEvent>(sync: true);
    await IOOverrides.runZoned(() async {
      final first = await view(pc, pc, '');
      await Future.wait(
        List.generate(8, (_) => view(pc, pc, '', after: first)),
      );
      expect(share.lists, 1);
      expect(share.stats, 0);
      final path = await file.resolveSymbolicLinks();
      events.add(FileSystemModifyEvent(path, false, false));
      expect((await view(pc, pc, '', after: first))['cursor'], first['cursor']);
      expect(share.stats, 1);
      await file.writeAsString('12345');
      for (var i = 0; i < 50; i++) {
        events.add(FileSystemModifyEvent(path, false, true));
      }
      final result = await view(pc, pc, '', after: first);
      expect(result['upserts'].single['size'], 5);
      expect(share.lists, 1);
      expect(share.stats, 2);
      await events.close();
      await pc.file('a').delete();
      final recovered = await view(pc, pc, '', after: result);
      expect(recovered['removed'], ['a']);
      expect(share.lists, 2);
    }, fsWatch: (_, _, _) => events.stream);
  });

  test(
    'unsupported filesystem recovers in-place edits without full listings on idle polls',
    () async {
      final share = _CountedShare(pc.root);
      pc.desk.share = share;
      final file = await pc.file('no-watcher').writeAsString('1');
      await IOOverrides.runZoned(() async {
        final first = await view(pc, pc, '');
        for (var i = 0; i < 10; i++) {
          await view(pc, pc, '', after: first);
        }
        expect(share.lists, 1);
        await file.writeAsString('updated');
        await awaitDrop(() async {
          final result = await view(pc, pc, '', after: first);
          return (result['upserts'] as List).isNotEmpty &&
              result['upserts'].single['size'] == 7;
        });
        expect(share.lists, 2);
      }, fsWatchIsSupported: () => false);
    },
  );

  test(
    'Windows case-only rename replaces the old display name without duplicates',
    () async {
      final before = await pc.file('Report.md').writeAsString('a');
      final first = await view(pc, pc, '');
      await before.rename(pc.file('REPORT.md').path);
      await awaitDrop(() async {
        final delta = await view(pc, pc, '', after: first);
        return paths(delta, 'upserts').contains('REPORT.md') &&
            (delta['removed'] as List).contains('Report.md');
      });
      final delta = await view(pc, pc, '', after: first);
      expect(paths(delta, 'upserts'), ['REPORT.md']);
      expect(delta['removed'], ['Report.md']);
    },
    skip: !Platform.isWindows,
  );

  test(
    'independent paired readers see only affected children and final names',
    () async {
      await pc.pair(phone);
      await pc.dir('Docs').create();
      await pc.file('Docs/untouched').writeAsString('1');
      await pc.file('Docs/old').writeAsString('12');
      await pc.file('Docs/gone').writeAsString('123');
      final initial = await view(phone, pc, 'Docs');
      final local = await view(pc, pc, 'Docs');
      expect(initial['cursor'], isA<String>());
      expect(initial['cursor'], local['cursor']);
      expect(
        paths(initial, 'entries'),
        unorderedEquals(['Docs/untouched', 'Docs/old', 'Docs/gone']),
      );

      await pc.file('Docs/old').rename(pc.file('Docs/新文件.md').path);
      await pc.file('Docs/新文件.md').writeAsString('final');
      await pc.dir('Docs/folder').create();
      await pc.file('Docs/gone').delete();
      await pc.file('Docs/.syncdesk-test.part').writeAsString('private');
      await pc.dir('Docs/.syncdesk-trash').create();
      await pc.file('elsewhere').writeAsString('irrelevant');
      await awaitDrop(() async {
        final delta = await view(phone, pc, 'Docs', after: initial);
        expect(delta.containsKey('entries'), isFalse);
        return paths(delta, 'upserts').contains('Docs/新文件.md') &&
            paths(delta, 'upserts').contains('Docs/folder') &&
            (delta['removed'] as List).length == 2;
      });

      final delta = await view(pc, pc, 'Docs', after: local);
      expect(
        paths(delta, 'upserts'),
        unorderedEquals(['Docs/新文件.md', 'Docs/folder']),
      );
      expect(delta['removed'], unorderedEquals(['Docs/gone', 'Docs/old']));
      expect(
        (delta['upserts'] as List).singleWhere((e) => !e['dir'])['size'],
        5,
      );
      final clean = await view(phone, pc, 'Docs', after: delta);
      expect(clean['cursor'], delta['cursor']);
      expect(clean['upserts'], isEmpty);
      expect(clean['removed'], isEmpty);

      await pc.file('Docs/新文件.md').delete();
      await awaitDrop(() async {
        final late = await view(phone, pc, 'Docs', after: initial);
        return (late['removed'] as List).contains('Docs/新文件.md') &&
            paths(late, 'upserts').single == 'Docs/folder';
      });
    },
  );

  test(
    'a same-length rewrite preserving mtime invalidates the thumbnail key',
    () async {
      await pc.pair(phone);
      final file = await phone.file('image.png').writeAsString('abc');
      final before = await file.lastModified();
      final local = await view(phone, phone, '');
      final initial = await view(pc, phone, '');
      final entry = initial['entries'].single;
      await file.writeAsString('xyz', flush: true);
      await file.setLastModified(before);
      await awaitDrop(() async {
        final delta = await view(pc, phone, '', after: initial);
        return (delta['upserts'] as List).isNotEmpty;
      });
      final delta = await view(phone, phone, '', after: local);
      final changed = delta['upserts'].single;
      expect(changed['time'], entry['time']);
      expect(changed['size'], entry['size']);
      expect(changed['stamp'], matches(RegExp(r'^[a-f0-9]{64}$')));
      expect((await view(pc, phone, ''))['entries'].single, changed);
      for (var i = 0; i < 8; i++) {
        await file.readAsBytes();
        await file.stat();
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final unchanged = await view(phone, phone, '', after: delta);
      expect(unchanged['cursor'], delta['cursor']);
      expect(unchanged['upserts'], isEmpty);
      await phone.desk.setActive(false);
      await phone.desk.setActive(true);
      expect((await view(phone, phone, ''))['entries'].single, changed);
    },
  );

  test(
    'deleted directory, moved share and bad cursors cannot leak old results',
    () async {
      await pc.pair(phone);
      await pc.dir('sub').create();
      final oldRoot = await view(phone, pc, '');
      final before = await view(phone, pc, 'sub');
      final wrongPath = await view(phone, pc, '', after: before);
      expect(paths(wrongPath, 'entries'), ['sub']);
      await pc.dir('sub').delete();
      await expectLater(
        view(phone, pc, 'sub', after: before),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('目录已移动'),
          ),
        ),
      );
      await pc.dir('sub').create();
      await pc.file('sub/fresh').writeAsString('1');
      expect(paths(await view(phone, pc, 'sub', after: before), 'entries'), [
        'sub/fresh',
      ]);
      pc.nextRoot = await Directory(p.join(box.path, 'replacement')).create();
      await pc.desk.call('root');
      await expectLater(
        view(phone, pc, '', after: oldRoot),
        throwsFormatException,
      );
      await expectLater(
        view(pc, pc, '', after: oldRoot),
        throwsFormatException,
      );
      await phone.desk.check(pc.id);
      expect((await view(phone, pc, ''))['entries'], isEmpty);
      await expectLater(
        view(phone, pc, '.syncdesk-trash'),
        throwsFormatException,
      );
    },
  );

  test(
    'resume renews the subscription, old list and strict copy stay unchanged',
    () async {
      await pc.pair(phone);
      final first = await view(pc, pc, '');
      await pc.desk.setActive(false);
      await pc.file('off.txt').writeAsString('123');
      await pc.desk.setActive(true);
      final reset = await view(pc, pc, '', after: first);
      expect(reset['cursor'], isNot(first['cursor']));
      expect(paths(reset, 'entries'), ['off.txt']);
      expect((await pc.desk.call('list', {})).keys, ['entries']);
      await pc.file('.syncdesk-x').writeAsString('private');
      await expectLater(
        pc.desk.entries(pc.id, '', strict: true),
        throwsFormatException,
      );
    },
  );

  test(
    'more than 64 missed revisions falls back to a consistent snapshot',
    () async {
      final first = await view(pc, pc, '');
      for (var i = 0; i < 65; i++) {
        await pc.file('changing').writeAsString('x' * (i + 1));
        await view(pc, pc, '', force: true);
      }
      final latest = await view(pc, pc, '', after: first);
      expect(latest['entries'].single['size'], 65);
      latest['entries'].single['size'] = -1;
      expect((await view(pc, pc, ''))['entries'].single['size'], 65);
    },
  );
}
