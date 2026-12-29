part of 'storage.dart';

// Only called with a hard-coded name or a locally derived ID. In particular,
// a peer cannot supply the path to a staging or recovery directory.
Future<Directory> _privateDirectory(Directory parent, String name) async {
  final dir = Directory(p.join(parent.path, name));
  if (await _entry(dir.path) == FileSystemEntityType.notFound) {
    await dir.create();
  }
  if (await _entry(dir.path) != FileSystemEntityType.directory ||
      !p.equals(await dir.resolveSymbolicLinks(), dir.path)) {
    throw const FormatException('临时目录或回收站路径无效');
  }
  _checkDropEntry(dir.path);
  return dir;
}

// A staged copy is always a newly created tree. Only remove data in its own
// reserved payload directory. Never traverse links, junctions or mount points.
Future<void> _discardPayload(Directory folder) async {
  _checkDropEntry(folder.path);
  if (!p.equals(await folder.resolveSymbolicLinks(), folder.path)) {
    throw const FormatException('临时目录路径无效');
  }
  await for (final entry in folder.list(followLinks: false)) {
    if (entry is Directory) {
      await _discardPayload(entry);
    } else if (entry is File) {
      _checkDropEntry(entry.path);
      await entry.delete();
    }
  }
  if (await folder.list(followLinks: false).isEmpty) await folder.delete();
}

Future<void> _unchanged(String path, Json expected) async {
  final type = await _entry(path);
  final dir = expected['dir'] == true;
  final stat = await FileStat.stat(path);
  if (type !=
          (dir ? FileSystemEntityType.directory : FileSystemEntityType.file) ||
      stat.type != type ||
      (!dir && stat.size != expected['size']) ||
      stat.modified.millisecondsSinceEpoch != expected['time']) {
    throw const FormatException('文件或目录已变化，请刷新后重新选择');
  }
  _checkDropEntry(path);
}

bool _overlappingPath(String a, String b) =>
    p.equals(a, b) || p.isWithin(a, b) || p.isWithin(b, a);

extension ReplacementStorage on Share {
  Future<String> _backup(String target, String key) async {
    final base = Directory(await root.resolveSymbolicLinks());
    final trash = await _privateDirectory(base, '.syncdesk-trash');
    final group = await _privateDirectory(trash, key);
    return p.join(group.path, p.basename(target));
  }

  // Do not move the user's old data until the incoming tree is complete.
  // The no-replace primitive never clobbers a concurrent Explorer write.
  Future<void> _swap(
    String source,
    String target,
    String backup,
    Json expected, {
    bool resuming = false,
    void Function()? guard,
  }) async {
    final prior = await _entry(backup) != FileSystemEntityType.notFound;
    if (prior && !resuming) throw const FormatException('回收站已有同名备份');
    final incoming = await _entry(source);
    if (prior &&
        incoming == FileSystemEntityType.notFound &&
        await _entry(target) != FileSystemEntityType.notFound) {
      // Both moves succeeded, but the final response was lost.
      return;
    }
    if (incoming != FileSystemEntityType.directory &&
        incoming != FileSystemEntityType.file) {
      throw const FormatException('待写入项目已变化，请重新选择');
    }
    _checkDropEntry(source);
    if (!prior) {
      await _unchanged(target, expected);
      guard?.call();
      await _publish(target, backup);
    }
    try {
      await _publish(source, target);
    } catch (_) {
      // Another process may have taken the final name. In that case keep
      // both versions, never overwrite that process's file on rollback.
      try {
        await _publish(backup, target);
      } catch (_) {
        throw const FormatException('写入失败，原件已保留在 .syncdesk-trash');
      }
      rethrow;
    }
    _onChange?.call();
  }

  Future<void> commitReplacement(
    String path,
    String owner,
    String key,
    Json expected,
  ) => _withTarget(path, owner, key, (work) async {
    final target = work.target;
    if (Share._inFlight.any(
      (s) =>
          s != target.toLowerCase() &&
          _overlappingPath(s, target.toLowerCase()),
    )) {
      throw const ResumeBusy();
    }
    final bucket = await _privateDirectory(work.folder, 'payload');
    final source = await Share(bucket).resolve(p.basename(target));
    final backup = await _backup(target, p.basename(work.folder.path));
    final pending = work.file('${_identifier(['swap', path])}.swap');
    final resume = await _plainFile(pending);
    if (!resume) await pending.create(exclusive: true);
    await _swap(
      source,
      target,
      backup,
      expected,
      resuming: resume,
      guard: work.op.guard,
    );
  }, commit: true);

  // A cut/paste stays a rename on the same volume. No copy-and-delete
  // fallback is safe if the original disappears or changes mid-operation.
  Future<void> moveChecked(
    String path,
    String destination,
    Json item,
    Json? existing,
  ) async {
    final source = await resolve(path);
    final target = await resolve(destination);
    final src = source.toLowerCase(), dst = target.toLowerCase();
    if (_overlappingPath(src, dst)) {
      throw const FormatException('不能移动到自身或替换来源的上级目录');
    }
    if (Share._inFlight.any(
      (s) => _overlappingPath(s, src) || _overlappingPath(s, dst),
    )) {
      throw const FormatException('文件正在传输，请稍后重试');
    }
    Share._inFlight.addAll([src, dst]);
    try {
      await _unchanged(source, item);
      if (existing != null) {
        await _swap(
          source,
          target,
          await _backup(target, randomKey()),
          existing,
        );
      } else {
        await _publish(source, target);
        _onChange?.call();
      }
    } finally {
      Share._inFlight.removeAll([src, dst]);
    }
  }
}
