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

  test('small-file hash hints never truncate data or reuse a digest', () async {
    final source = file(path);
    for (final size in [0, 1, 65535, 65536, 65537]) {
      final data = Uint8List(size);
      if (size > 0) data.last = 123;
      await source.writeAsBytes(data);
      final expected = sha256.convert(data).toString();
      expect(await fileSha256(source.path, sizeHint: size), expected);
      expect(await fileSha256(source.path, sizeHint: 0), expected);
    }
    await source.writeAsBytes(bytes);
    final modified = await source.lastModified();
    expect(await fileSha256(source.path, sizeHint: 6), digest);
    await source.writeAsBytes(bytes.reversed.toList());
    await source.setLastModified(modified);
    expect(await fileSha256(source.path, sizeHint: 6), isNot(digest));
    await source.delete();
    await expectLater(
      fileSha256(source.path, sizeHint: 6),
      throwsA(isA<FileSystemException>()),
    );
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

  test(
    'fragmented input preserves the first sample, block and short tail',
    () async {
      const block = 4 * 1024 * 1024;
      const prefix = block + 77031;
      final data = Uint8List(block + 196609);
      for (var i = 0; i < data.length; i++) {
        data[i] = i % 251;
      }
      final expected = sha256.convert(data).toString();
      final progress = <int>[];
      final first = Completer<void>();
      Stream<List<int>> chunks() async* {
        yield Uint8List.sublistView(data, 0, 13);
        await first.future.timeout(const Duration(seconds: 2));
        for (int i = 13; i < prefix; i += 8191) {
          final end = i + 8191;
          yield Uint8List.sublistView(data, i, end > prefix ? prefix : end);
        }
        throw const SocketException('adapter changed');
      }

      await expectLater(
        storage.writeResumable(
          path,
          owner,
          transfer,
          data.length,
          44,
          0,
          chunks(),
          digest: expected,
          progress: (position) {
            progress.add(position);
            if (!first.isCompleted) first.complete();
          },
        ),
        throwsA(isA<SocketException>()),
      );
      expect(progress.first, 13);
      expect(progress, contains(block));
      expect(progress.length, lessThan(100));
      expect(await file(path).exists(), isFalse);
      await Share(root).receiveResumable(
        path,
        owner,
        transfer,
        data.length,
        44,
        (offset) async {
          expect(offset, prefix);
          return Stream.value(Uint8List.sublistView(data, offset));
        },
        digest: expected,
      );
      expect(await fileSha256(file(path).path), expected);
    },
  );

  test('cancelling a stalled large file discards its buffered tail', () async {
    final input = StreamController<List<int>>();
    final first = Completer<void>();
    final writing = storage.writeResumable(
      path,
      owner,
      transfer,
      2 * 1024 * 1024,
      44,
      0,
      input.stream,
      progress: (_) {
        if (!first.isCompleted) first.complete();
      },
    );
    final cancelled = expectLater(writing, throwsFormatException);
    input.add([1]);
    await first.future.timeout(const Duration(seconds: 2));
    input.add([2, 3]);
    await Future<void>.delayed(Duration.zero);
    await storage
        .cancelResume(owner, transfer)
        .timeout(const Duration(seconds: 2));
    await cancelled;
    await input.close();
    expect(await staged('.part'), isEmpty);
    expect(await staged('.log'), isEmpty);
    expect(await file(path).exists(), isFalse);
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
    'one reservation scans the prefix once and keeps the complete-file check',
    () async {
      final data = Uint8List(4 * 1024 * 1024 + 8192);
      data[0] = 7;
      data.last = 42;
      final hash = sha256.convert(data).toString();
      final prefix = data.length - 2048;
      final scans = <int>[];
      var elapsed = Duration.zero;
      storage = Share(
        root,
        onResumeScan: (bytes, duration) {
          scans.add(bytes);
          elapsed += duration;
        },
      );
      Future<void> interrupt(String name) async {
        await expectLater(
          storage.writeResumable(
            name,
            owner,
            transfer,
            data.length,
            44,
            0,
            Stream.value(Uint8List.sublistView(data, 0, prefix)),
            digest: hash,
          ),
          throwsFormatException,
        );
      }

      // The legacy split API must still distrust the gap between two calls.
      await interrupt('split.bin');
      final split = await storage.resumeStatus(
        'split.bin',
        owner,
        transfer,
        data.length,
        44,
        digest: hash,
      );
      await storage.writeResumable(
        'split.bin',
        owner,
        transfer,
        data.length,
        44,
        split.offset,
        Stream.value(Uint8List.sublistView(data, split.offset)),
        digest: hash,
      );
      expect(scans, [prefix, prefix]);
      final baseline = elapsed;
      scans.clear();
      elapsed = Duration.zero;

      await interrupt(path);
      final offsets = <int>[];
      final progress = <int>[];
      final previous = await storage.receiveResumable(
        path,
        owner,
        transfer,
        data.length,
        44,
        (offset) async {
          offsets.add(offset);
          final other = Share(root);
          await expectLater(
            other.resumeStatus(
              path,
              owner,
              transfer,
              data.length,
              44,
              digest: hash,
            ),
            throwsA(isA<ResumeBusy>()),
          );
          await expectLater(
            other.write(path, Stream.value(data), data.length),
            throwsA(isA<ResumeBusy>()),
          );
          return Stream.value(Uint8List.sublistView(data, offset));
        },
        digest: hash,
        progress: progress.add,
      );
      expect(previous, (offset: prefix, complete: false));
      expect(offsets, [prefix]);
      expect(progress.last, data.length);
      expect(scans, [prefix]);
      expect(await fileSha256(file(path).path), hash);
      stdout.writeln(
        'Resume journal for $prefix bytes: '
        'split 2 scans ${baseline.inMicroseconds} us, '
        'single 1 scan ${elapsed.inMicroseconds} us',
      );
      final duplicate = await storage.receiveResumable(
        path,
        owner,
        transfer,
        data.length,
        44,
        (_) async => fail('A lost receipt must not open the source again'),
        digest: hash,
      );
      expect(duplicate, (offset: data.length, complete: true));
    },
  );

  test('new receive revalidates a damaged prefix after a restart', () async {
    await expectLater(send(0, [1, 2]), throwsFormatException);
    await expectLater(send(2, [3, 4]), throwsFormatException);
    final partial = (await staged('.part')).single;
    final originalTime = await partial.lastModified();
    await partial.writeAsBytes([1, 2, 9, 4]);
    await partial.setLastModified(originalTime);
    final offsets = <int>[];
    await Share(root).receiveResumable(path, owner, transfer, 6, 123, (
      offset,
    ) async {
      offsets.add(offset);
      expect(await partial.readAsBytes(), [1, 2]);
      return Stream.value(bytes.sublist(offset));
    }, digest: digest);
    expect(offsets, [2]);
    expect(await file(path).readAsBytes(), bytes);
  });

  test(
    'same-size prefix tampering during range negotiation cannot publish',
    () async {
      await expectLater(send(0, [1, 2]), throwsFormatException);
      final partial = (await staged('.part')).single;
      await expectLater(
        storage.receiveResumable(path, owner, transfer, 6, 123, (offset) async {
          expect(offset, 2);
          final time = await partial.lastModified();
          await partial.writeAsBytes([9, 2]);
          await partial.setLastModified(time);
          return Stream.value(bytes.sublist(offset));
        }, digest: digest),
        throwsFormatException,
      );
      expect(await file(path).exists(), isFalse);
      expect((await status()).offset, 0);
    },
  );

  test(
    'cancelling while opening the range releases the target and late response',
    () async {
      await expectLater(send(0, [1, 2]), throwsFormatException);
      final opening = Completer<void>();
      final lateRange = Completer<Stream<List<int>>>();
      final discarded = Completer<void>();
      final input = StreamController<List<int>>(onCancel: discarded.complete);
      final receiving = storage.receiveResumable(
        path,
        owner,
        transfer,
        6,
        123,
        (offset) {
          expect(offset, 2);
          opening.complete();
          return lateRange.future;
        },
        digest: digest,
      );
      final cancelled = expectLater(receiving, throwsFormatException);
      await opening.future;
      await Share(
        root,
      ).cancelResume(owner, transfer).timeout(const Duration(seconds: 2));
      await cancelled;
      await storage.write(path, Stream.value(bytes), bytes.length);
      lateRange.complete(input.stream);
      await discarded.future.timeout(const Duration(seconds: 2));
      await input.close();
      expect(await file(path).readAsBytes(), bytes);
      expect(await staged('.part'), isEmpty);
      expect(await staged('.log'), isEmpty);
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
