part of 'desk.dart';

const _contentFolders = {
  'chatRoot': 'Chats',
  'thumbRoot': 'Thumbnails',
  'syncRoot': 'FolderSync',
};

bool _overlaps(String a, String b) =>
    p.equals(a, b) || p.isWithin(a, b) || p.isWithin(b, a);

Future<void> _plainLocation(String path) async {
  if (!p.isAbsolute(path) ||
      !p.equals(p.normalize(path), path) ||
      await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.directory ||
      !p.equals(path, await Directory(path).resolveSymbolicLinks())) {
    throw const FormatException('存储目录不可用或包含链接，请检查磁盘和访问权限');
  }
  checkSyncEntry(path);
}

Map<String, String> _locationsIn(String root, Iterable<String> keys) => {
  for (final key in keys) key: p.join(root, _contentFolders[key]!),
};

const _missingContent = FormatException('原存储目录或聊天数据库已变更，请重新连接原磁盘后重试');

Future<void> _checkOwner(Json location) async {
  final root = location['root'];
  if (root is! String || !validId(location['marker'])) throw _missingContent;
  await _plainLocation(root);
  final marker = File(p.join(root, '.hardchat'));
  if (await FileSystemEntity.type(marker.path, followLinks: false) !=
          FileSystemEntityType.file ||
      await marker.length() != 64 ||
      await marker.readAsString() != location['marker']) {
    throw _missingContent;
  }
}

// A live SQLite handle may still point at the old volume after a mount
// changes. Check the paths themselves before opening, copying or retiring.
Future<void> _checkStoredContent(
  Map<String, String> paths,
  Json? location,
) async {
  final chat = paths['chatRoot'];
  if (chat == null) throw _missingContent;
  if (location == null) {
    await _plainLocation(chat);
  } else {
    await _checkOwner(location);
    for (final entry in paths.entries) {
      if (!p.equals(
        entry.value,
        p.join(location['root'], _contentFolders[entry.key]!),
      )) {
        throw _missingContent;
      }
      await _plainLocation(entry.value);
    }
  }
  final db = File(p.join(chat, 'messages.sqlite'));
  if (await FileSystemEntity.type(db.path, followLinks: false) !=
          FileSystemEntityType.file ||
      await db.length() == 0) {
    throw _missingContent;
  }
  checkSyncEntry(db.path);
}

extension _ContentLocation on Desk {
  // The encrypted device profile holds only the location and a random marker.
  // Never quietly replace missing removable storage with an empty chat store.
  Future<void> _openContentLocations(Json info) async {
    final defaults = {
      for (final key in _contentFolders.keys)
        if (info[key] is String) key: info[key] as String,
    };
    final record = settings['contentLocation'];
    if (record == null) {
      await _openStores(defaults, rebind: false);
      return;
    }
    try {
      if (record is! Json || record['root'] is! String) throw _missingContent;
      final paths = _locationsIn(record['root'], defaults.keys);
      await _checkStoredContent(paths, record);
      await _openStores(paths, rebind: true);
    } catch (_) {
      throw const FormatException('无法打开迁移后的数据，请重新连接原存储设备，检查访问权限后重启硬传。');
    }
  }

  Future<void> _openStores(
    Map<String, String> paths, {
    required bool rebind,
  }) async {
    final chat = paths['chatRoot'];
    if (chat != null) {
      await _openChat(chat);
      if (rebind) await native('setContentRoot', {'path': _chatRoot});
    }
    await _covers.open(paths['thumbRoot'], share.root);
    await _initViewerCache(paths['thumbRoot']);
    await _folderStore.open(paths['syncRoot'], share.root);
    _contentPaths
      ..clear()
      ..addAll(paths);
  }

  void _closeStores() {
    _chats?.close();
    _chats = null;
    _covers.close();
    _folderStore.close();
  }

  Future<Json> _moveLocalContent(Json args) async {
    if (args.isNotEmpty) throw const FormatException('请通过系统选择存储目录');
    final selected = await native('pickContentRoot', {});
    if (selected == null) return {'cancelled': true};
    if (selected is! String || selected.isEmpty) {
      throw const FormatException('请选择本地文件夹');
    }
    await _plainLocation(selected);
    return _contentMaintenance(() async {
      if (_contentPaths['chatRoot'] == null) {
        throw const FormatException('本机聊天存储不可用');
      }
      final old = Map.of(_contentPaths);
      final previous = settings['contentLocation'];
      if (previous != null && previous is! Json) throw _missingContent;
      await _checkStoredContent(old, previous);
      final shared = await share.root.exists()
          ? await share.root.resolveSymbolicLinks()
          : share.root.absolute.path;
      if (p.equals(shared, selected) ||
          p.isWithin(shared, selected) ||
          old.values.any(
            (dir) => p.equals(dir, selected) || p.isWithin(dir, selected),
          ) ||
          previous != null &&
              (p.equals(previous['root'], selected) ||
                  p.isWithin(previous['root'], selected)) ||
          _sharedInbox != null &&
              _overlaps(_sharedInbox!.root.path, selected)) {
        throw const FormatException('请选择共享目录和现有数据目录以外的文件夹');
      }
      final dest = await Directory(selected).createTemp('硬传数据-');
      final target = _locationsIn(dest.path, old.keys);
      final marker = randomKey();
      final location = {'root': dest.path, 'marker': marker};
      final manifest = _ContentCopy(dest);
      try {
        await _plainLocation(dest.path);
        manifest.staged.add(
          await File(p.join(dest.path, '.nomedia')).create(exclusive: true),
        );
        final markerFile = File(p.join(dest.path, '.hardchat'));
        manifest.staged.add(await markerFile.create(exclusive: true));
        await markerFile.writeAsString(marker, flush: true);
        manifest.owner = location;
        await persist();
        await _checkStoredContent(old, previous);
        _closeStores();
        try {
          await _checkStoredContent(old, previous);
          for (final root in old.entries) {
            await manifest.copy(
              root.value,
              target[root.key]!,
              optional: previous == null && root.key == 'thumbRoot',
            );
          }
          await _checkStoredContent(target, location);
          await _openStores(target, rebind: true);
          settings['contentLocation'] = location;
          await persist();
        } catch (_) {
          if (previous == null) {
            settings.remove('contentLocation');
          } else {
            settings['contentLocation'] = previous;
          }
          _closeStores();
          await _checkStoredContent(old, previous);
          await _openStores(old, rebind: true);
          rethrow;
        }
      } catch (e) {
        await manifest.discard();
        if (e is FormatException) rethrow;
        throw const FormatException('转移失败，原数据已保留。请检查目标磁盘空间、文件占用和写入权限。');
      }
      // From now on restart uses only the verified copy. A locked old file
      // must never roll back a successful commit or overwrite newer content.
      final clean = await manifest.retire(old, previous, target);
      return {
        'path': dest.path,
        'count': manifest.files.length,
        'bytes': manifest.bytes,
        if (!clean) 'pendingCleanup': true,
      };
    });
  }
}

// Never recursively remove a selected directory. Only retire individual
// source files that still match the verified copy and then empty folders.
class _ContentCopy {
  _ContentCopy(this.dest);
  final Directory dest;
  Json? owner;
  int bytes = 0;
  final files = <(String, String, int, DateTime)>[];
  final folders = <String>[];
  final staged = <FileSystemEntity>[];

  Future<void> copy(
    String source,
    String target, {
    bool optional = false,
  }) async {
    final dir = Directory(source);
    staged.add(await Directory(target).create());
    if (optional && !await dir.exists()) return;
    await _plainLocation(source);
    folders.add(source);
    await for (final item in dir.list(followLinks: false)) {
      final path = item.path;
      final next = p.join(target, p.basename(path));
      checkSyncEntry(path);
      if (item is Directory) {
        await copy(path, next);
        continue;
      }
      if (item is! File || !p.equals(await item.resolveSymbolicLinks(), path)) {
        throw const FormatException('原数据包含链接，已中止转移');
      }
      final stat = await item.stat();
      final digest = await fileSha256(path, sizeHint: stat.size);
      final file = File(next);
      staged.add(await file.create(exclusive: true));
      final output = await file.open(mode: FileMode.writeOnly);
      try {
        await for (final chunk in item.openRead()) {
          await output.writeFrom(chunk);
        }
        await output.flush();
      } finally {
        await output.close();
      }
      await file.setLastModified(stat.modified);
      if (await file.length() != stat.size ||
          (await file.lastModified()).millisecondsSinceEpoch !=
              stat.modified.millisecondsSinceEpoch ||
          await fileSha256(next, sizeHint: stat.size) != digest ||
          (await item.lastModified()) != stat.modified) {
        throw const FormatException('文件在转移时发生变化或校验失败，原数据已保留');
      }
      bytes += stat.size;
      files.add((path, digest, stat.size, stat.modified));
    }
  }

  Future<bool> retire(
    Map<String, String> old,
    Json? previous,
    Map<String, String> target,
  ) async {
    // A replacement disk at the old path must never be cleaned up. If the
    // destination disappeared during the settings commit, retain the source.
    try {
      await _checkStoredContent(target, owner);
      await _checkStoredContent(old, previous);
    } catch (_) {
      return false;
    }
    var clean = true;
    for (final (path, digest, size, time) in files) {
      try {
        final f = File(path);
        checkSyncEntry(path);
        if (!p.equals(await f.resolveSymbolicLinks(), path) ||
            await f.length() != size ||
            await f.lastModified() != time ||
            await fileSha256(path, sizeHint: size) != digest) {
          clean = false;
          continue;
        }
        if (previous != null) await _checkOwner(previous);
        await f.delete();
      } catch (_) {
        clean = false;
      }
    }
    for (final path in folders.reversed) {
      try {
        if (previous != null) await _checkOwner(previous);
        await _plainLocation(path);
        await Directory(path).delete();
      } catch (_) {
        clean = false;
      }
    }
    if (previous != null && clean) {
      try {
        final root = previous['root'] as String;
        await _checkOwner(previous);
        final mark = File(p.join(root, '.hardchat'));
        await mark.delete();
        final hidden = File(p.join(root, '.nomedia'));
        if (await hidden.exists() && await hidden.length() == 0) {
          await hidden.delete();
        }
        await Directory(root).delete();
      } catch (_) {
        clean = false;
      }
    }
    return clean;
  }

  Future<void> discard() async {
    try {
      await _plainLocation(dest.path);
      if (owner != null) await _checkOwner(owner!);
      for (final entry in staged.reversed) {
        checkSyncEntry(entry.path);
        if (p.isWithin(dest.path, await entry.resolveSymbolicLinks())) {
          await entry.delete();
        }
      }
      await dest.delete();
    } catch (_) {
      // Leave an inaccessible temporary directory alone.
    }
  }
}
