import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/storage.dart';
import 'drop_fixture.dart';

void main() {
  late Directory sandbox, out;
  late DropNode pc, phone;
  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('syncdesk-export-');
    pc = DropNode(Directory(p.join(sandbox.path, 'pc')), 'Windows');
    phone = DropNode(Directory(p.join(sandbox.path, 'phone')), 'Android');
    out = await Directory(p.join(sandbox.path, 'unshared')).create();
    await pc.start();
    await phone.start();
    await pc.pair(phone);
  });
  tearDown(() async {
    await Future.wait([pc.desk.stop(), phone.desk.stop()]);
    final resolved = await sandbox.resolveSymbolicLinks();
    if (p.isWithin(
          await Directory.systemTemp.resolveSymbolicLinks(),
          resolved,
        ) &&
        p.basename(resolved).startsWith('syncdesk-export-')) {
      await sandbox.delete(recursive: true);
    }
  });
  Future<Json> request(DropNode source) async => {
    'items': [
      for (final item in await pc.desk.entries(source.id, ''))
        {
          ...item,
          'device': source.id,
          'shareId': (await source.desk.snapshot())['shareId'],
        },
    ],
    'token': dropToken,
    'dir': pc.root.path,
  };
  test(
    'one-use shell export handles reconnect, Unicode names, empty files and directories without sharing them',
    () async {
      await phone.dir('相册/空白').create(recursive: true);
      await phone.file('相册/资料.txt').writeAsString('sample data');
      await phone.file('空文件.txt').writeAsString('');
      final args = await request(phone);
      await expectLater(
        pc.desk.call('exportFiles', args),
        throwsFormatException,
      );
      pc.exports[dropToken] = out.path;
      pc.desk.failReads = 1;
      final result = await pc.desk.call('exportFiles', args);
      expect(result['names'], [for (final item in args['items']) item['name']]);
      await expectLater(
        pc.desk.call('exportFiles', args),
        throwsFormatException,
      );
      expect(await Directory(p.join(out.path, '相册', '空白')).exists(), isTrue);
      expect(await File(p.join(out.path, '空文件.txt')).length(), 0);
      expect(
        await File(p.join(out.path, '相册', '资料.txt')).readAsString(),
        'sample data',
      );
      expect(await pc.desk.entries(pc.id, ''), isEmpty);
      expect(await pc.tasks(), isEmpty);
      expect(pc.desk.saved, isEmpty);
      expect(jsonEncode(await pc.desk.snapshot()), isNot(contains('unshared')));
      expect(pc.saved, isNot(contains(dropToken)));
    },
  );
  test(
    'can export a local file but rejects stale share IDs and shared staging paths',
    () async {
      await pc.file('draft.txt').writeAsString('keep this');
      final args = await request(pc);
      pc.exports[dropToken] = (await pc.dir('public-folder').create()).path;
      await expectLater(
        pc.desk.call('exportFiles', args),
        throwsFormatException,
      );
      pc.exports[dropToken] = out.path;
      await expectLater(
        pc.desk.call('exportFiles', {
          ...args,
          'items': [
            {...args['items'].first as Json, 'shareId': randomKey()},
          ],
        }),
        throwsFormatException,
      );
      expect(await out.list().isEmpty, isTrue);
      pc.exports[dropToken] = out.path;
      await pc.desk.call('exportFiles', args);
      expect(
        await File(p.join(out.path, 'draft.txt')).readAsString(),
        'keep this',
      );
      expect(await pc.file('draft.txt').readAsString(), 'keep this');
    },
  );
  test('cancelling during a read never publishes partial contents', () async {
    await phone.file('x.txt').writeAsString('x');
    final args = await request(phone);
    pc.exports[dropToken] = out.path;
    final gate = pc.desk.reading = Completer<void>();
    final done = expectLater(
      pc.desk.call('exportFiles', args),
      throwsFormatException,
    );
    await awaitDrop(
      () async => (await pc.desk.snapshot())['export']?['name'] == 'x.txt',
    );
    await pc.desk.call('cancelExport', {'token': dropToken});
    gate.complete();
    await done;
    expect(await File(p.join(out.path, 'x.txt')).exists(), isFalse);
    expect((await pc.desk.snapshot())['export'], isNull);
  });
}
