part of 'storage.dart';

const _syncChanged = FormatException('同步目标已经变化，请重新扫描后处理');
const _syncInvalid = FormatException('文件夹同步参数无效');

bool _syncFile(Json? item) =>
    item != null &&
    item['dir'] == false &&
    item['size'] is int &&
    item['size'] >= 0 &&
    item['time'] is int &&
    item['hash'] is String &&
    _hexId.hasMatch(item['hash']);

// Re-resolve after receiving a stream. An ancestor may have changed since
// the original scan. In particular, do not follow Windows reparse points.
Future<void> _syncLocation(Share share, String path, String target) async {
  final base = await share.root.resolveSymbolicLinks();
  if (!p.equals(await share.resolve(path), target) ||
      !p.isWithin(base, target)) {
    throw _syncChanged;
  }
  final parent = p.dirname(target);
  if (await _entry(parent) != FileSystemEntityType.directory) {
    throw _syncChanged;
  }
  if (Platform.isWindows) {
    for (var dir = parent; !p.equals(dir, base); dir = p.dirname(dir)) {
      _checkDropEntry(dir);
    }
  }
}

// Size and modification time cannot distinguish in-place edits with a
// restored timestamp. Pin the file by its digest before any destructive move.
Future<Json> _syncVerify(String target, Json expected) async {
  final dir = expected['dir'] == true;
  if (await _entry(target) !=
      (dir ? FileSystemEntityType.directory : FileSystemEntityType.file)) {
    throw _syncChanged;
  }
  _checkDropEntry(target);
  final stat = await FileStat.stat(target);
  if (dir) {
    if (!await Directory(target).list(followLinks: false).isEmpty) {
      throw _syncChanged;
    }
  } else if (stat.size != expected['size'] ||
      await fileSha256(target) != expected['hash']) {
    throw _syncChanged;
  }
  final version = <String, dynamic>{
    'dir': dir,
    'time': stat.modified.millisecondsSinceEpoch,
    'size': stat.size,
  };
  await _unchanged(target, version);
  return version;
}

/// Apply a single action in the shared tree. The owner and transfer key
/// identify one file version, including its expected destination. Uploads
/// and downloads both use the normal checkpoint journal in a separate
/// namespace. Even a fully verified payload stays private until 'write'.
Future<Json> applySyncChange(
  Share share,
  String path, {
  required String action,
  Json? expected,
  Json? source,
  Stream<List<int>>? bytes,
  int offset = 0,
  required String owner,
  required String key,
  required void Function() guard,
}) async {
  if (!_hexId.hasMatch(owner) || !_hexId.hasMatch(key)) throw _syncInvalid;
  final syncOwner = _identifier(['sync', owner]);
  guard();
  if (action == 'cancel') {
    await share.cancelResume(syncOwner, key);
    return {};
  }
  final copying = action == 'offset' || action == 'write';
  if (copying) {
    if (!_syncFile(source) ||
        expected != null && !_syncFile(expected) ||
        action == 'write' &&
            (bytes == null || offset < 0 || offset > source!['size'])) {
      throw _syncInvalid;
    }
  } else if (action == 'trash') {
    if (expected == null || (expected['dir'] != true && !_syncFile(expected))) {
      throw _syncInvalid;
    }
  } else if (action != 'mkdir' || expected != null) {
    throw _syncInvalid;
  }
  return share._withTarget(path, syncOwner, key, (work) async {
    final target = work.target;
    final lock = target.toLowerCase();
    if (Share._inFlight.any(
      (entry) => entry != lock && _overlappingPath(entry, lock),
    )) {
      throw const ResumeBusy();
    }
    void check() {
      work.op.guard();
      guard();
    }

    await _syncLocation(share, path, target);
    check();
    final type = await _entry(target);
    if (expected == null && type != FileSystemEntityType.notFound ||
        expected != null &&
            type !=
                (expected['dir'] == true
                    ? FileSystemEntityType.directory
                    : FileSystemEntityType.file)) {
      throw _syncChanged;
    }
    if (expected != null) _checkDropEntry(target);
    final stage = work.file('${_identifier(['sync', path])}.tmp');
    if (action == 'mkdir') {
      final dir = Directory(stage.path);
      if (await _entry(dir.path) != FileSystemEntityType.notFound) {
        throw _syncChanged;
      }
      await dir.create();
      try {
        await _syncLocation(share, path, target);
        check();
        await _publish(dir.path, target);
        work.onChange?.call();
      } finally {
        if (await _entry(dir.path) == FileSystemEntityType.directory) {
          await dir.delete();
        }
      }
    } else if (action == 'trash') {
      final backup = await share._backup(target, randomKey());
      final verified = await _syncVerify(target, expected!);
      await _syncLocation(share, path, target);
      check();
      await _publish(target, backup);
      try {
        // A child may have appeared between the emptiness check and rename.
        // Roll back without replacing anything created at the original name.
        await _unchanged(backup, verified);
        if (expected['dir'] == true &&
            !await Directory(backup).list(followLinks: false).isEmpty) {
          throw _syncChanged;
        }
      } catch (_) {
        try {
          await _publish(backup, target);
        } catch (_) {
          throw const FormatException('同步目标发生变化，原件已保留在 .syncdesk-trash');
        }
        rethrow;
      }
      work.onChange?.call();
    } else {
      final size = source!['size'] as int;
      final time = source['time'] as int;
      final pending = _Partial(
        _Work(work.folder, stage.path, work.op, null),
        path,
        size,
        time,
        source['hash'],
      );
      final position = await pending.recover();
      check();
      if (action == 'offset') return {'offset': position.offset};
      if (position.offset != offset) {
        throw const FormatException('同步续传位置已变化，请重试');
      }
      if (!position.complete) {
        await pending.append(offset, bytes!, (_) => check());
      }
      check();
      if (await _entry(stage.path) != FileSystemEntityType.file) {
        throw _syncChanged;
      }
      _checkDropEntry(stage.path);
      try {
        await stage.setLastModified(DateTime.fromMillisecondsSinceEpoch(time));
      } on FileSystemException {
        // Some Android storage providers disallow preserving timestamps.
      } on ArgumentError {
        // The source timestamp may be outside the destination's range.
      }
      await _syncLocation(share, path, target);
      if (expected == null) {
        check();
        await _publish(stage.path, target);
        work.onChange?.call();
      } else {
        final verified = await _syncVerify(target, expected);
        final backup = await share._backup(target, randomKey());
        await _syncLocation(share, path, target);
        await share._swap(stage.path, target, backup, verified, guard: check);
      }
      try {
        await pending.log.delete();
      } on FileSystemException {
        // A committed file is valid even if cleanup must be retried.
      }
    }
    try {
      await work.folder.delete();
    } on FileSystemException {
      // Only remove an empty per-transfer folder, never another payload.
    }
    return <String, dynamic>{};
  }, commit: true);
}
