part of 'storage.dart';

class ResumeBusy implements Exception {
  const ResumeBusy();
  @override
  String toString() => '同名文件正在传输，请稍后重试';
}

typedef ResumePosition = ({int offset, bool complete});
final _hexId = RegExp(r'^[a-f0-9]{64}$');
const _blockSize = 4 * 1024 * 1024;
const _recordSize = 40;
const _writeSize = 64 * 1024;

String _identifier(List<Object?> fields) =>
    sha256.convert(utf8.encode(jsonEncode(fields))).toString();

// A transfer can contain a tree of files. All its streams participate in the
// same cancellation, including an iterator blocked on a stalled connection.
class _Batch {
  final operations = <_Operation>{};
  Future<void>? cleaning;
  bool committing = false;
}

final _batches = <(String, String), _Batch>{};

class _Operation {
  final stopped = Completer<void>();
  bool cancelled = false;
  StreamIterator<List<int>>? input;
  Completer<Stream<List<int>>>? _opening;
  void guard() {
    if (cancelled) throw const FormatException('传输已取消');
  }

  void cancel() {
    cancelled = true;
    final pending = _opening;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(const FormatException('传输已取消'));
    }
    input?.cancel().ignore();
  }

  // A range request may still be waiting for HTTP headers when the user
  // cancels. Release the target now and discard any late response.
  Future<Stream<List<int>>> open(
    Future<Stream<List<int>>> Function(int offset) source,
    int offset,
  ) async {
    guard();
    final pending = _opening = Completer<Stream<List<int>>>();
    try {
      unawaited(
        Future<Stream<List<int>>>.sync(() => source(offset)).then<void>(
          (stream) {
            if (pending.isCompleted) {
              _discardInput(stream).ignore();
            } else {
              pending.complete(stream);
            }
          },
          onError: (Object error, StackTrace trace) {
            if (!pending.isCompleted) pending.completeError(error, trace);
          },
        ),
      );
      return await pending.future;
    } finally {
      _opening = null;
    }
  }
}

Future<void> _discardInput(Stream<List<int>> stream) async {
  await stream.listen(null, onError: (Object _) {}).cancel();
}

Future<FileSystemEntityType> _entry(String path) =>
    FileSystemEntity.type(path, followLinks: false);

Future<bool> _plainFile(File file) async {
  final type = await _entry(file.path);
  if (type == FileSystemEntityType.notFound) return false;
  if (type != FileSystemEntityType.file) {
    throw const FormatException('续传数据路径无效');
  }
  return true;
}

class _Work {
  _Work(this.folder, this.target, this.op, this.onChange, [this.onResumeScan]);
  final Directory folder;
  final String target;
  final _Operation op;
  final void Function()? onChange;
  final void Function(int bytesRead, Duration elapsed)? onResumeScan;
  File file(String name) => File(p.join(folder.path, name));
}

extension ResumeStorage on Share {
  (String, String) _batchKey(String owner, String transfer) {
    if (!_hexId.hasMatch(owner) || !_hexId.hasMatch(transfer)) {
      throw const FormatException('传输标识无效');
    }
    return (
      p.normalize(root.absolute.path).toLowerCase(),
      _identifier([owner, transfer]),
    );
  }

  Future<Directory> _staging(String key, {required bool create}) async {
    final base = await root.resolveSymbolicLinks();
    var folder = Directory(base);
    for (final name in ['.syncdesk-resume', key]) {
      folder = Directory(p.join(folder.path, name));
      if (await _entry(folder.path) == FileSystemEntityType.notFound) {
        if (!create) return Directory(p.join(base, '.syncdesk-resume', key));
        await folder.create();
      }
      if (await _entry(folder.path) != FileSystemEntityType.directory ||
          !p.equals(await folder.resolveSymbolicLinks(), folder.path)) {
        throw const FormatException('续传目录无效');
      }
    }
    return folder;
  }

  Future<String> _resolveTarget(
    Directory dir,
    String path,
    bool staged,
  ) async => staged
      ? Share(await _privateDirectory(dir, 'payload')).resolve(path)
      : resolve(path);

  Future<T> _withTarget<T>(
    String path,
    String owner,
    String transfer,
    Future<T> Function(_Work) action, {
    bool staged = false,
    bool commit = false,
  }) async {
    final key = _batchKey(owner, transfer);
    final batch = _batches.putIfAbsent(key, _Batch.new);
    if (batch.cleaning != null ||
        batch.committing ||
        (commit && batch.operations.isNotEmpty)) {
      throw const ResumeBusy();
    }
    if (commit) batch.committing = true;
    final op = _Operation();
    batch.operations.add(op);
    String? acquired;
    try {
      final dir = await _staging(key.$2, create: true);
      final target = await _resolveTarget(dir, path, staged);
      if (!Share._inFlight.add(target.toLowerCase())) throw const ResumeBusy();
      acquired = target.toLowerCase();
      op.guard();
      return await action(
        _Work(dir, target, op, staged ? null : _onChange, onResumeScan),
      );
    } finally {
      if (commit) batch.committing = false;
      if (acquired != null) Share._inFlight.remove(acquired);
      batch.operations.remove(op);
      if (batch.operations.isEmpty && batch.cleaning == null) {
        _batches.remove(key);
      }
      op.stopped.complete();
    }
  }

  Future<ResumePosition> resumeStatus(
    String path,
    String owner,
    String transfer,
    int length,
    int time, {
    String? digest,
    bool staged = false,
  }) => _withTarget(
    path,
    owner,
    transfer,
    (work) => _Partial(work, path, length, time, digest).recover(),
    staged: staged,
  );

  Future<void> writeResumable(
    String path,
    String owner,
    String transfer,
    int length,
    int time,
    int offset,
    Stream<List<int>> bytes, {
    String? digest,
    bool staged = false,
    void Function(int absoluteBytes)? progress,
  }) => _withTarget(path, owner, transfer, (work) async {
    final file = _Partial(work, path, length, time, digest);
    final previous = await file.recover();
    if (previous.complete) {
      progress?.call(length);
      return;
    }
    if (offset != previous.offset) throw const FormatException('续传起点不一致，请重新查询');
    await file.append(offset, bytes, progress);
  }, staged: staged);

  /// Negotiate a ranged read and append under a single target reservation.
  /// No verified offset survives this operation. A retry, even in the same
  /// process, must verify the durable checkpoint journal again.
  Future<ResumePosition> receiveResumable(
    String path,
    String owner,
    String transfer,
    int length,
    int time,
    Future<Stream<List<int>>> Function(int offset) source, {
    required String digest,
    bool staged = false,
    void Function(int absoluteBytes)? progress,
  }) => _withTarget(path, owner, transfer, (work) async {
    final file = _Partial(work, path, length, time, digest);
    final position = await file.recover();
    work.op.guard();
    if (position.complete) return position;
    final input = await work.op.open(source, position.offset);
    var consumed = false;
    try {
      work.op.guard();
      // External writers do not participate in _inFlight. Re-resolve both
      // directories after obtaining the stream, and still hash all bytes on
      // disk before the exclusive, no-replace publish.
      final dir = await _staging(p.basename(work.folder.path), create: false);
      if (!p.equals(dir.path, work.folder.path) ||
          !p.equals(await _resolveTarget(dir, path, staged), work.target) ||
          await _entry(work.target) != FileSystemEntityType.notFound) {
        throw const FormatException('接收目录或文件已变化');
      }
      await file.append(
        position.offset,
        input,
        progress,
        onListen: () => consumed = true,
      );
      return position;
    } finally {
      if (!consumed) {
        await _discardInput(input).catchError((Object _) {});
      }
    }
  }, staged: staged);

  Future<void> resumeDirectory(
    String path,
    String owner,
    String transfer, {
    bool staged = false,
  }) => _withTarget(path, owner, transfer, (work) async {
    final id = _identifier(['directory', path]);
    final marker = work.file('$id.dir');
    final created = await _plainFile(marker);
    final type = await _entry(work.target);
    if (type == FileSystemEntityType.directory && created) return;
    if (type != FileSystemEntityType.notFound) {
      throw const FormatException('同名文件或目录已存在');
    }
    final stage = Directory(work.file('$id.tmp').path);
    if (await _entry(stage.path) != FileSystemEntityType.notFound) {
      throw const FormatException('临时目录已存在');
    }
    await stage.create();
    try {
      work.op.guard();
      await _publish(stage.path, work.target);
      work.onChange?.call();
      if (!created) await marker.create(exclusive: true);
    } finally {
      if (await _entry(stage.path) == FileSystemEntityType.directory) {
        await stage.delete();
      }
    }
  }, staged: staged);

  Future<void> cancelResume(String owner, String transfer) async {
    final key = _batchKey(owner, transfer);
    final batch = _batches.putIfAbsent(key, _Batch.new);
    return batch.cleaning ??= _cleanBatch(key, batch);
  }

  Future<void> _cleanBatch((String, String) key, _Batch batch) async {
    try {
      for (final op in batch.operations) {
        op.cancel();
      }
      await Future.wait(batch.operations.map((op) => op.stopped.future));
      final dir = await _staging(key.$2, create: false);
      if (!await dir.exists()) return;
      final owned = RegExp(r'^[a-f0-9]{64}\.(part|log|dir|tmp|swap)$');
      // No recursive deletes, no caller-supplied paths, no following links.
      await for (final item in dir.list(followLinks: false)) {
        final name = p.basename(item.path);
        if (item is Directory && name == 'payload') {
          await _discardPayload(item);
          continue;
        }
        if (!owned.hasMatch(name)) continue;
        if (item is File || item is Directory && name.endsWith('.tmp')) {
          await item.delete();
        }
      }
      if (await dir.list(followLinks: false).isEmpty) await dir.delete();
    } finally {
      _batches.remove(key);
    }
  }
}

class _Hash implements Sink<Digest> {
  late final sink = sha256.startChunkedConversion(this);
  late Digest value;
  @override
  void add(Digest digest) => value = digest;
  @override
  void close() {}
  Digest finish() {
    sink.close();
    return value;
  }
}

// A checkpoint is an 8-byte cumulative offset plus a 32-byte SHA-256 of this
// block. Only flushed bytes are indexed. A short final record, modified block,
// or unexpected bytes past the last checkpoint never extend a resume offset.
({int offset, int records, int bytes}) _verifyBlocks(
  String part,
  String log,
  int length,
) {
  final data = File(part).openSync();
  try {
    final journal = File(log).openSync();
    try {
      int offset = 0, records = 0;
      final size = data.lengthSync();
      final buffer = Uint8List(65536);
      while (true) {
        final record = journal.readSync(_recordSize);
        if (record.length != _recordSize) break;
        final end = ByteData.sublistView(record).getInt64(0);
        if (end < offset ||
            (end == offset && length != 0) ||
            end > length ||
            end > size ||
            end - offset > _blockSize) {
          break;
        }
        final hash = _Hash();
        var remaining = end - offset;
        while (remaining > 0) {
          final n = data.readIntoSync(buffer, 0, min(remaining, buffer.length));
          if (n == 0) throw const FileSystemException('临时文件读取中断');
          hash.sink.add(Uint8List.sublistView(buffer, 0, n));
          remaining -= n;
        }
        if (hash.finish() != Digest(record.sublist(8))) break;
        offset = end;
        records++;
        if (end == length) break;
      }
      return (offset: offset, records: records, bytes: data.positionSync());
    } finally {
      journal.closeSync();
    }
  } finally {
    data.closeSync();
  }
}

Future<({int offset, int records, int bytes})> _verified(
  String file,
  String log,
  int length,
) => Isolate.run(() => _verifyBlocks(file, log, length));

Future<void> _trim(File file, int length) async {
  if (await file.length() == length) return;
  final handle = await file.open(mode: FileMode.append);
  try {
    await handle.truncate(length);
  } finally {
    await handle.close();
  }
}

class _Partial {
  _Partial(this.work, String path, this.length, int time, this.digest) {
    if (length < 0 || digest != null && !_hexId.hasMatch(digest!)) {
      throw const FormatException('续传元数据无效');
    }
    final key = _identifier(['file', path, length, time, digest]);
    partial = work.file('$key.part');
    log = work.file('$key.log');
  }
  final _Work work;
  final int length;
  final String? digest;
  late final File partial, log;

  Future<({int offset, int records, int bytes})> _scan(File data) async {
    final observer = work.onResumeScan;
    final timer = observer == null ? null : (Stopwatch()..start());
    final scan = await _verified(data.path, log.path, length);
    observer?.call(scan.bytes, timer!.elapsed);
    return scan;
  }

  Future<ResumePosition> recover() async {
    final target = File(work.target);
    final hasPartial = await _plainFile(partial);
    final hasLog = await _plainFile(log);
    final type = await _entry(work.target);
    if (type != FileSystemEntityType.notFound) {
      if (type == FileSystemEntityType.file &&
          hasLog &&
          !hasPartial &&
          await target.length() == length) {
        final verified = await _scan(target);
        if (verified.records > 0 &&
            verified.offset == length &&
            (digest == null ||
                await fileSha256(target.path, sizeHint: length) == digest)) {
          return (offset: length, complete: true);
        }
      }
      throw const FormatException('同名文件已存在或内容已更改');
    }
    if (!hasPartial || !hasLog) {
      if (hasPartial) await partial.delete();
      if (hasLog) await log.delete();
      return (offset: 0, complete: false);
    }
    final checked = await _scan(partial);
    work.op.guard();
    await _trim(partial, checked.offset);
    await _trim(log, checked.records * _recordSize);
    if (checked.offset == length && checked.records > 0) {
      await finish();
      return (offset: length, complete: true);
    }
    return (offset: checked.offset, complete: false);
  }

  Future<void> finish() async {
    if (await partial.length() != length ||
        digest != null &&
            await fileSha256(partial.path, sizeHint: length) != digest) {
      await partial.delete();
      await log.delete();
      throw const FormatException('文件校验失败，请重新传输');
    }
    work.op.guard();
    await _publish(partial.path, work.target);
    work.onChange?.call();
  }

  Future<void> append(
    int offset,
    Stream<List<int>> bytes,
    void Function(int)? progress, {
    void Function()? onListen,
  }) async {
    work.op.guard();
    if (!await _plainFile(partial)) await partial.create(exclusive: true);
    if (!await _plainFile(log)) await log.create(exclusive: true);
    final data = await partial.open(mode: FileMode.append);
    try {
      if (await data.length() != offset) throw const FormatException('临时文件已更改');
      final journal = await log.open(mode: FileMode.append);
      try {
        final start = offset;
        final combine = length - start >= 1024 * 1024;
        late final buffer = Uint8List(_writeSize);
        int buffered = 0;
        int committed = offset;
        var block = _Hash();
        var committing = false;
        Future<void> checkpoint() async {
          committing = true;
          final record = Uint8List(_recordSize);
          ByteData.sublistView(record).setInt64(0, offset);
          record.setRange(8, _recordSize, block.finish().bytes);
          block = _Hash();
          await data.flush();
          await journal.writeFrom(record);
          await journal.flush();
          committed = offset;
          committing = false;
        }

        Future<void> drain() async {
          // Never replay a failed write. Recovery trims any bytes past the
          // last verified record, including a partially written buffer.
          final count = buffered;
          buffered = 0;
          await data.writeFrom(buffer, 0, count);
          block.sink.addSlice(buffer, 0, count, false);
          offset += count;
        }

        work.op.guard();
        final input = work.op.input = StreamIterator(bytes);
        onListen?.call();
        try {
          while (await input.moveNext()) {
            work.op.guard();
            final chunk = input.current;
            if (chunk.length > length - offset - buffered) {
              throw const FormatException('文件长度异常');
            }
            int begin = 0;
            while (begin < chunk.length) {
              work.op.guard();
              final room = min(length, committed + _blockSize) - offset;
              final count = min(chunk.length - begin, room);
              // Publish the first progress sample immediately. Thereafter
              // merge small TLS fragments up to a write or checkpoint boundary.
              if (buffered > 0 ||
                  combine && offset != start && count < min(_writeSize, room)) {
                // The first TLS fragment can end anywhere. Align subsequent
                // flushes to the file, so a stall at a block boundary still
                // publishes that exact offset after a partial first read.
                final limit = min(_writeSize - offset % _writeSize, room);
                final take = min(count, limit - buffered);
                buffer.setRange(buffered, buffered + take, chunk, begin);
                buffered += take;
                begin += take;
                if (buffered < limit) continue;
                await drain();
              } else {
                await data.writeFrom(chunk, begin, begin + count);
                block.sink.addSlice(chunk, begin, begin + count, false);
                offset += count;
                begin += count;
              }
              progress?.call(offset);
              if (offset - committed == _blockSize && offset < length) {
                await checkpoint();
              }
            }
          }
          work.op.guard();
          if (offset != length) throw const FormatException('传输中断，请重试');
          await checkpoint();
        } catch (_) {
          if (!work.op.cancelled && !committing) {
            // The network guard may itself have failed. Do not notify it
            // again before sealing this short block. A failed checkpoint
            // must never be retried with a newly reset hash.
            if (buffered > 0) await drain();
            if (committed < offset && offset < length) await checkpoint();
          }
          rethrow;
        } finally {
          work.op.input = null;
          await input.cancel();
        }
      } finally {
        await journal.close();
      }
    } finally {
      await data.close();
    }
    await finish();
  }
}
