import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/storage.dart';
import 'drop_fixture.dart';

class _Endpoint extends DropEndpoint {
  _Endpoint(super.native);
  bool interrupt = false;
  final uploads = <(String, int)>[];
  final simulatedDrop = Completer<void>();
  @override
  Future<HttpClientResponse> request(
    String key,
    String op, {
    Json? data,
    String? path,
    String? range,
    Stream<List<int>>? stream,
    int? length,
    bool head = false,
    Map<String, String>? headers,
  }) {
    if (op == 'sync-apply' && stream != null) {
      final metadata = jsonDecode(
        utf8.decode(base64Url.decode(headers!['x-sync-meta']!)),
      );
      uploads.add((metadata['path'] as String, metadata['offset'] as int));
      if (interrupt) {
        interrupt = false;
        stream = _interrupt(stream);
      }
    }
    return super.request(
      key,
      op,
      data: data,
      path: path,
      range: range,
      stream: stream,
      length: length,
      head: head,
      headers: headers,
    );
  }

  Stream<List<int>> _interrupt(Stream<List<int>> input) async* {
    var sent = 0;
    await for (final block in input) {
      yield block;
      sent += block.length;
      if (sent >= 6 << 20) {
        simulatedDrop.complete();
        await Future<void>.delayed(const Duration(milliseconds: 300));
        throw const SocketException('link lost');
      }
    }
  }
}

class _SyncDevice extends DropNode {
  _SyncDevice(super.root, super.platform);
  @override
  Future<void> start() async {
    desk = _Endpoint(native);
    await desk.start();
  }

  @override
  Future<dynamic> native(String op, Json args) async {
    final value = await super.native(op, args);
    if (op == 'info') {
      return {...value as Json, 'syncRoot': '${root.path}-sync'};
    }
    return value;
  }
}

void main() {
  late Directory box;
  late _SyncDevice pc, phone;
  late String task;
  Future<List<Json>> jobs() async =>
      List<Json>.from((await pc.desk.snapshot())['syncJobs']);
  Future<Json> info() async => (await jobs()).single;
  Future<void> until(bool Function(Json) matches) async {
    final timer = Stopwatch()..start();
    while (timer.elapsed.inSeconds < 14) {
      final j = await info();
      if (matches(j)) return;
      await Future<void>.delayed(const Duration(milliseconds: 55));
    }
    fail('task did not settle: ${await info()}');
  }

  Future<void> create({
    String mode = 'both',
    bool deletes = false,
    bool grant = true,
    String localPath = 'Docs',
    String remotePath = 'Mobile',
  }) async {
    if (grant) await phone.grant(pc);
    final result = await pc.desk.call('syncCreate', {
      'peer': phone.id,
      'mode': mode,
      'deletes': deletes,
      'localPath': localPath,
      'remotePath': remotePath,
      'shareId': pc.desk.settings['shareId'],
      'peerShare': phone.desk.settings['shareId'],
    });
    task = result['id'];
  }

  Future<void> command(String op, [Json extra = const {}]) async {
    await pc.desk.call(op, {'id': task, ...extra});
  }

  Future<void> resolve(String choice) async {
    final c = (await info())['conflicts'].single;
    await command('syncResolve', {
      'path': c['path'],
      'token': c['token'],
      'choice': choice,
    });
  }

  Future<void> connect() async {
    phone.desk.notice(pc.desk.hello, '127.0.0.1');
    pc.desk.notice(phone.desk.hello, '127.0.0.1');
    await Future.wait([pc.desk.check(phone.id), phone.desk.check(pc.id)]);
  }

  setUp(() async {
    box = await Directory.systemTemp.createTemp('syncdesk-paired-folders-');
    pc = _SyncDevice(Directory(p.join(box.path, 'pc')), 'Windows');
    phone = _SyncDevice(Directory(p.join(box.path, 'mobile')), 'Android');
    await Future.wait([pc.start(), phone.start()]);
    await pc.dir('Docs').create();
    await phone.dir('Mobile').create();
    await pc.pair(phone);
  });
  tearDown(() async {
    await Future.wait([pc.desk.stop(), phone.desk.stop()]);
    final target = await box.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), target) &&
        p.basename(target).startsWith('syncdesk-paired-folders-')) {
      await box.delete(recursive: true);
    }
  });
  test(
    'two-way recursive copies, automatic incremental edits, safe deletes and no echo',
    () async {
      await pc.dir('Docs/空目录').create();
      await phone.dir('Mobile/旅行').create();
      await pc.file('Docs/说明.txt').writeAsString('pc');
      await phone.file('Mobile/旅行/empty').create();
      await phone.file('Mobile/旅行/sample').writeAsString('mobile');
      await pc.file('elsewhere').writeAsString('private');
      await create(deletes: true);
      await until((j) => j['status'] == 'idle' && j['copied'] == 3);
      expect(await phone.file('Mobile/说明.txt').readAsString(), 'pc');
      expect(await phone.file('elsewhere').exists(), false);
      expect(await phone.dir('Mobile/空目录').exists(), true);
      expect(await pc.file('Docs/旅行/empty').length(), 0);
      final file = phone.file('Mobile/说明.txt');
      final mtime = await file.lastModified();
      await file.writeAsString('XX');
      await file.setLastModified(mtime);
      await until((j) => j['copied'] == 4);
      expect(await pc.file('Docs/说明.txt').readAsString(), 'XX');
      await pc.dir('Docs/旅行').delete(recursive: true);
      await until((j) => j['deleted'] == 3);
      expect(await phone.dir('Mobile/旅行').exists(), false);
      expect(await phone.dir('.syncdesk-trash').exists(), true);
      await command('syncNow');
      await until((j) => j['status'] == 'idle');
      expect((await info())['copied'], 4);
      expect((await info())['conflicts'], isEmpty);
    },
  );
  for (final onPC in [true, false]) {
    test(
      'recreated default root on ${onPC ? 'PC' : 'phone'} cannot propagate deletes',
      () async {
        await pc.file('important.txt').writeAsString('preserve');
        await create(deletes: true, localPath: '', remotePath: '');
        await until((j) => j['status'] == 'idle' && j['copied'] == 1);
        final affected = onPC ? pc : phone;
        final other = onPC ? phone : pc;
        final original = affected.desk.settings['shareId'];
        await affected.desk.stop();
        await affected.root.rename(p.join(box.path, 'relocated'));
        await affected.start();
        await connect();
        expect(affected.desk.settings['shareId'], isNot(original));
        await until((j) => j['status'] == 'error');
        expect((await info())['error'], contains('共享目录已更换'));
        expect(await other.file('important.txt').readAsString(), 'preserve');
        expect((await info())['deleted'], 0);
      },
    );
  }

  test(
    'reset after moving the active default folder changes its scope',
    () async {
      final initial = pc.desk.settings['shareId'];
      await pc.desk.call('root', {'reset': true});
      expect(pc.desk.settings['shareId'], initial);
      await pc.root.rename(p.join(box.path, 'moved-default'));
      await pc.desk.call('root', {'reset': true});
      expect(pc.desk.settings['shareId'], isNot(initial));
      expect(await pc.root.exists(), true);
    },
  );

  test(
    'offline edits detected on reconnection, both versions land on both devices',
    () async {
      final l = pc.file('Docs/report.txt'), r = phone.file('Mobile/report.txt');
      await l.writeAsString('original');
      await create();
      await until((j) => j['copied'] == 1);
      await pc.desk.setActive(false);
      await l.writeAsString('edited on desktop');
      await r.writeAsString('edited on phone');
      await phone.file('Mobile/later').writeAsString('queued');
      await pc.desk.setActive(true);
      await connect();
      await until((j) => j['status'] == 'conflict');
      expect(await r.readAsString(), 'edited on phone');
      expect(await pc.file('Docs/later').readAsString(), 'queued');
      await resolve('both');
      await until((j) => j['status'] == 'idle' && j['copied'] >= 4);
      for (final folder in [phone.dir('Mobile'), pc.dir('Docs')]) {
        final copy =
            (await folder.list().where((f) => f.path.contains('冲突副本')).toList())
                    .single
                as File;
        expect(await copy.readAsString(), 'edited on phone');
      }
      expect(await r.readAsString(), 'edited on desktop');
      expect(await l.readAsString(), 'edited on desktop');
    },
  );
  test(
    'one-way read-only pull, ignore divergent edits, pause and restore after restart',
    () async {
      final l = pc.file('Docs/doc'), r = phone.file('Mobile/doc');
      await l.writeAsString('old');
      await r.writeAsString('new');
      await expectLater(create(grant: false), throwsFormatException);
      await create(mode: 'pull', grant: false);
      await until((j) => j['status'] == 'conflict');
      await resolve('ignore');
      await until((j) => j['status'] == 'idle');
      await command('syncPause', {'paused': true});
      await pc.desk.stop();
      await pc.start();
      await connect();
      expect((await info())['paused'], true);
      await r.writeAsString('newer');
      await pc.file('Docs/keep-local').writeAsString('private');
      await command('syncPause', {'paused': false});
      await until((j) => j['status'] == 'conflict');
      await expectLater(resolve('local'), throwsFormatException);
      await resolve('remote');
      await until((j) => j['copied'] == 1);
      expect(await l.readAsString(), 'newer');
      expect(await phone.file('Mobile/keep-local').exists(), false);
      await command('syncRemove');
      expect(await jobs(), isEmpty);
      expect(await l.exists(), true);
      expect(await r.exists(), true);
    },
  );
  test(
    'push requires live permission and refuses overlapping or replaced roots',
    () async {
      await pc.file('Docs/file').writeAsString('a');
      await create(mode: 'push');
      await until((j) => j['copied'] == 1);
      await expectLater(
        create(mode: 'push', grant: false),
        throwsFormatException,
      );
      await expectLater(
        phone.desk.call('syncCreate', {
          'mode': 'pull',
          'localPath': 'Mobile',
          'remotePath': 'Docs',
          'peer': pc.id,
        }),
        throwsFormatException,
      );
      await phone.desk.call('grant', {'device': pc.id, 'write': false});
      await pc.desk.check(phone.id);
      await pc.file('Docs/file').writeAsString('B');
      await command('syncNow');
      await until((j) => j['status'] == 'error');
      expect(await phone.file('Mobile/file').readAsString(), 'a');
      await phone.grant(pc);
      await command('syncNow');
      await until((j) => j['copied'] == 2);
      await pc.file('Docs/file').delete();
      await command('syncNow');
      await until((j) => j['status'] == 'idle');
      expect(await phone.file('Mobile/file').readAsString(), 'B');
      phone.nextRoot = await phone.dir('alternate').create();
      await phone.dir('alternate/Mobile').create();
      await phone.desk.call('root');
      await pc.desk.check(phone.id);
      await command('syncNow');
      await until((j) => j['status'] == 'error');
      expect(await phone.dir('alternate/Mobile').list().isEmpty, true);
      await pc.desk.call('forget', {'device': phone.id});
      expect(await jobs(), isEmpty);
    },
  );
  test(
    'decisions are bound to content, delete/edit conflicts do not overwrite unseen versions',
    () async {
      final l = pc.file('Docs/file'), r = phone.file('Mobile/file');
      await l.writeAsString('shared');
      await create(deletes: true);
      await until((j) => j['copied'] == 1);
      await l.delete();
      await r.writeAsString('first');
      await command('syncNow');
      await until((j) => j['status'] == 'conflict');
      final token = (await info())['conflicts'].single['token'];
      await r.writeAsString('second');
      await resolve('local');
      await until(
        (j) =>
            j['status'] == 'conflict' &&
            j['conflicts'].single['token'] != token,
      );
      expect(await r.readAsString(), 'second');
      await resolve('remote');
      await until((j) => j['copied'] == 2);
      expect(await l.readAsString(), 'second');
    },
  );
  test(
    'an earlier-sorting edit does not discard an interrupted file checkpoint',
    () async {
      final endpoint = pc.desk as _Endpoint;
      endpoint.interrupt = true;
      final source = await pc
          .file('Docs/z.bin')
          .writeAsBytes(Uint8List(9 << 20));
      await create(mode: 'push');
      await endpoint.simulatedDrop.future.timeout(const Duration(seconds: 15));
      await pc.file('Docs/a.txt').writeAsString('later addition');
      expect(await phone.file('Mobile/z.bin').exists(), isFalse);
      await until((j) => j['status'] == 'idle' && j['copied'] == 2);
      expect(endpoint.uploads.first, ('z.bin', 0));
      expect(endpoint.uploads[1].$1, 'z.bin');
      expect(endpoint.uploads[1].$2, greaterThanOrEqualTo(4 << 20));
      expect(
        await fileSha256(phone.file('Mobile/z.bin').path),
        await fileSha256(source.path),
      );
    },
  );
}
