import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/storage.dart';

void main() {
  late Directory root;
  late Share storage;
  final owner = randomKey(), transfer = randomKey();
  const path = '示例 #1.bin';
  const bytes = [1, 2, 3, 4, 5, 6];
  final digest = sha256.convert(bytes).toString();
  File file(String relative) => File(p.join(root.path, relative));
  Future<List<File>> staged(String suffix) => root
      .list(recursive: true, followLinks: false)
      .where((e) => e is File && e.path.endsWith(suffix))
      .cast<File>()
      .toList();
  Future<ResumePosition> status() =>
      storage.resumeStatus(path, owner, transfer, 6, 123, digest: digest);
  Future<void> send(
    int offset,
    List<int> data, {
    void Function(int)? progress,
  }) => storage.writeResumable(
    path,
    owner,
    transfer,
    6,
    123,
    offset,
    Stream.value(data),
    digest: digest,
    progress: progress,
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('syncdesk-storage-');
    storage = Share(root);
  });
  tearDown(() async {
    final target = await root.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), target) &&
        p.basename(target).startsWith('syncdesk-storage-')) {
      await root.delete(recursive: true);
    }
  });

  test(
    'uninterrupted and resumed writes stay hidden until publication and tolerate lost ACK',
    () async {
      expect(await status(), (offset: 0, complete: false));
      await expectLater(send(0, [1, 2]), throwsFormatException);
      expect(await storage.list(''), isEmpty);
      expect(await file(path).exists(), isFalse);
      storage = Share(root);
      expect(await status(), (offset: 2, complete: false));
      for (final check in [
        storage.resumeStatus(
          path,
          randomKey(),
          transfer,
          6,
          123,
          digest: digest,
        ),
      ]) {
        expect((await check).offset, 0);
      }
      expect(
        (await storage.resumeStatus(
          path,
          owner,
          randomKey(),
          6,
          123,
          digest: digest,
        )).offset,
        0,
      );
      expect(
        (await storage.resumeStatus(
          path,
          owner,
          transfer,
          6,
          124,
          digest: digest,
        )).offset,
        0,
      );
      expect(
        (await storage.resumeStatus(
          path,
          owner,
          transfer,
          6,
          123,
          digest: randomKey(),
        )).offset,
        0,
      );
      await expectLater(send(0, bytes), throwsFormatException);
      final progress = <int>[];
      await send(2, [3, 4, 5, 6], progress: progress.add);
      expect(progress.last, 6);
      expect(await fileSha256(file(path).path), digest);
      expect(
        await Share(
          root,
        ).resumeStatus(path, owner, transfer, 6, 123, digest: digest),
        (offset: 6, complete: true),
      );
      await send(0, bytes);
      await storage.cancelResume(owner, transfer);
      await storage.cancelResume(owner, transfer);
      expect(await file(path).readAsBytes(), bytes);
      expect(await staged('.part'), isEmpty);
      expect(await staged('.log'), isEmpty);
      await expectLater(status(), throwsFormatException);
    },
  );

  test(
    'disk corruption, torn log and unrecorded bytes rollback to verified prefix',
    () async {
      await expectLater(send(0, [1, 2]), throwsFormatException);
      await expectLater(send(2, [3, 4]), throwsFormatException);
      final partial = (await staged('.part')).single;
      await partial.writeAsBytes([1, 2, 0, 4, 5]);
      await (await staged(
        '.log',
      )).single.writeAsBytes([7, 8], mode: FileMode.append);
      storage = Share(root);
      expect(await status(), (offset: 2, complete: false));
      expect(await partial.readAsBytes(), [1, 2]);
      await send(2, [3, 4, 5, 6]);
      await file(path).writeAsBytes([1, 2, 3, 4, 5, 0]);
      await expectLater(status(), throwsFormatException);
      expect(await file(path).readAsBytes(), [1, 2, 3, 4, 5, 0]);
    },
  );

  test(
    'reject oversize and incorrect final digest, then restart cleanly',
    () async {
      await expectLater(send(0, [...bytes, 7]), throwsFormatException);
      await expectLater(send(0, [1, 2, 3, 4, 5, 0]), throwsFormatException);
      expect(await file(path).exists(), isFalse);
      expect((await status()).offset, 0);
      await send(0, bytes);
      await expectLater(
        storage.write(path, Stream.value([5]), 1),
        throwsFormatException,
      );
      expect(await file(path).readAsBytes(), bytes);
    },
  );

  test(
    'busy writers are isolated across Share instances and cancellation wakes stalled streams',
    () async {
      final data = StreamController<List<int>>();
      final first = Completer<void>();
      final writing = storage.writeResumable(
        path,
        owner,
        transfer,
        6,
        123,
        0,
        data.stream,
        digest: digest,
        progress: (_) => first.complete(),
      );
      final cancelled = expectLater(writing, throwsFormatException);
      data.add([1, 2]);
      await first.future;
      final other = Share(root);
      await expectLater(
        other.resumeStatus(path, owner, transfer, 6, 123),
        throwsA(isA<ResumeBusy>()),
      );
      await expectLater(
        other.write(path, Stream.value(bytes), 6),
        throwsA(isA<ResumeBusy>()),
      );
      await other
          .cancelResume(owner, transfer)
          .timeout(const Duration(seconds: 2));
      await cancelled;
      await data.close();
      expect(await staged('.part'), isEmpty);
      expect(await staged('.log'), isEmpty);
      expect(await file(path).exists(), isFalse);
    },
  );

  test('socket interruption saves a short final checkpoint', () async {
    Stream<List<int>> interrupted() async* {
      yield [1, 2, 3];
      throw const SocketException('lost connection');
    }

    await expectLater(
      storage.writeResumable(
        path,
        owner,
        transfer,
        6,
        123,
        0,
        interrupted(),
        digest: digest,
      ),
      throwsA(isA<SocketException>()),
    );
    expect((await status()).offset, 3);
    await send(3, [4, 5, 6]);
    expect(await file(path).readAsBytes(), bytes);
  });

  test('a conflicting file appearing at commit is never overwritten', () async {
    await expectLater(
      send(0, bytes, progress: (_) => file(path).writeAsStringSync('existing')),
      throwsFormatException,
    );
    expect(await file(path).readAsString(), 'existing');
    await storage.cancelResume(owner, transfer);
    expect(await file(path).readAsString(), 'existing');
  });

  test(
    'directory markers allow the same transfer only, empty files and completed siblings survive cancellation',
    () async {
      await storage.resumeDirectory('项目', owner, transfer);
      await storage.resumeDirectory('项目/文件', owner, transfer);
      await Share(root).resumeDirectory('项目/文件', owner, transfer);
      await expectLater(
        storage.resumeDirectory('项目', owner, randomKey()),
        throwsFormatException,
      );
      final emptyDigest = sha256.convert([]).toString();
      await storage.writeResumable(
        '项目/文件/empty',
        owner,
        transfer,
        0,
        1,
        0,
        const Stream.empty(),
        digest: emptyDigest,
      );
      expect(
        await storage.resumeStatus(
          '项目/文件/empty',
          owner,
          transfer,
          0,
          1,
          digest: emptyDigest,
        ),
        (offset: 0, complete: true),
      );
      await expectLater(send(0, [1, 2]), throwsFormatException);
      await storage.cancelResume(owner, transfer);
      expect(await file('项目/文件/empty').length(), 0);
      expect(await staged('.part'), isEmpty);
      expect(await staged('.dir'), isEmpty);
      await expectLater(
        storage.resumeDirectory('项目', owner, transfer),
        throwsFormatException,
      );
    },
  );

  test(
    'reserved paths, invalid IDs and malformed metadata never enter the shared tree',
    () async {
      for (final bad in [
        '../outside',
        '.syncdesk-resume/a',
        r'..\bad',
        'file:stream',
      ]) {
        await expectLater(
          storage.resumeStatus(bad, owner, transfer, 0, 1),
          throwsFormatException,
        );
      }
      await expectLater(
        storage.cancelResume('../other', transfer),
        throwsFormatException,
      );
      await expectLater(
        storage.resumeStatus(path, owner, transfer, -1, 1),
        throwsFormatException,
      );
      await expectLater(
        storage.resumeStatus(path, owner, transfer, 0, 1, digest: 'bad'),
        throwsFormatException,
      );
      expect(await storage.list(''), isEmpty);
    },
  );

  test(
    'large chunks resume across 4 MiB boundaries and preserve the full digest',
    () async {
      final bytes = Uint8List(4 * 1024 * 1024 + 1024);
      bytes[0] = 1;
      bytes.last = 2;
      final digest = sha256.convert(bytes).toString();
      final first = bytes.length - 53;
      await expectLater(
        storage.writeResumable(
          path,
          owner,
          transfer,
          bytes.length,
          44,
          0,
          Stream.value(Uint8List.sublistView(bytes, 0, first)),
          digest: digest,
        ),
        throwsFormatException,
      );
      expect(
        (await storage.resumeStatus(
          path,
          owner,
          transfer,
          bytes.length,
          44,
          digest: digest,
        )).offset,
        first,
      );
      await storage.writeResumable(
        path,
        owner,
        transfer,
        bytes.length,
        44,
        first,
        Stream.value(Uint8List.sublistView(bytes, first)),
        digest: digest,
      );
      expect(await fileSha256(file(path).path), digest);
    },
  );
}
