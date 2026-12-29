part of 'desk.dart';

// Android owns publication into <private root>/<UUID>/<name>. Never accept
// an absolute filename from the UI or let another peer list the inbox.
final _inboxId = RegExp(r'^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$');
final _offerPath = RegExp(r'^SyncDeskSend-([a-f0-9]{64})/');

extension _ShareInbox on Desk {
  Json get _claimedShares => settings['sharedOrigins'] ??= <String, dynamic>{};

  Future<List<Json>> _pendingShares() async {
    final root = _sharedInbox!.root.path;
    final claimed = _claimedShares.keys.toSet();
    final result = await native('sharedInbox', {});
    if (result['error'] is String) _shareError = result['error'];
    if (result['importing'] == true) return [];
    final files = <Json>[];
    for (final entry in result['files'] as List) {
      final path = entry['path'];
      if (path is! String || !p.isAbsolute(path)) continue;
      final ref = p.basename(p.dirname(path));
      if (!_inboxId.hasMatch(ref) ||
          claimed.contains(ref) ||
          _claimedShares.containsKey(ref)) {
        continue;
      }
      final name = p.basename(path);
      if (path != p.join(root, ref, name) ||
          name != entry['name'] ||
          entry['size'] is! int ||
          entry['size'] < 0 ||
          entry['dir'] != false) {
        continue;
      }
      try {
        checkedName(name);
      } on FormatException {
        _shareError = '有文件名不兼容，请改名后重新分享';
        continue;
      }
      files.add({
        'path': ref,
        'name': name,
        'size': entry['size'],
        'dir': false,
      });
      if (files.length == 512) break;
    }
    return files;
  }

  Future<Json> _inboxSnapshot() async {
    if (_sharedInbox == null || _processingShares) return {};
    try {
      await _collectShares();
      final files = await _pendingShares();
      final error = _shareError;
      _shareError = null;
      return {'sharedFiles': files, 'sharedError': ?error};
    } on Exception {
      return {'sharedError': '暂时无法读取分享文件，请检查存储空间并重试'};
    }
  }

  Future<File> _sharedCopy(String ref, String name) async {
    if (!_inboxId.hasMatch(ref) || _sharedInbox == null) {
      throw const FormatException('分享来源不可用');
    }
    return File(await _sharedInbox!.resolve(joinPath(ref, name)));
  }

  // Each recipient sees a distinct protocol path bound to one live offer.
  // The regular version + ranged file requests still work on older receivers.
  Future<File?> _offeredFile(String peer, String path) async {
    final match = _offerPath.firstMatch(path);
    if (match == null) return null;
    final task = _tasks
        .where(
          (t) =>
              t['outgoing'] == true &&
              t['sharedRef'] != null &&
              t['key'] == match[1] &&
              t['to'] == peer &&
              t['path'] == path &&
              _activeTask(t),
        )
        .firstOrNull;
    if (task == null ||
        _claimedShares[task['sharedRef']] != task['name'] ||
        !trusted.containsKey(peer)) {
      throw const FormatException('分享文件已失效或不属于当前设备');
    }
    final file = await _sharedCopy(task['sharedRef'], task['name']);
    if (!_activeTask(task) || !trusted.containsKey(peer)) {
      throw const FormatException('分享已结束');
    }
    return file;
  }

  Future<Json> _processShares(Json args, {required bool dismiss}) async {
    if (_sharedInbox == null || _processingShares) {
      throw const FormatException('分享正在处理或当前不可用');
    }
    _processingShares = true;
    try {
      final paths = List<String>.from(args['paths'] as List).toSet();
      final targets = dismiss
          ? <String>{}
          : List<String>.from(args['devices'] as List).toSet();
      if (paths.isEmpty ||
          paths.length > 512 ||
          (!dismiss &&
              (targets.isEmpty || targets.length * paths.length > 512))) {
        throw const FormatException('请选择文件和接收设备，每次最多 512 个发送任务');
      }
      final selected = (await _pendingShares())
          .where((e) => paths.contains(e['path']))
          .toList();
      if (selected.length != paths.length) {
        throw const FormatException('分享项目已变化，请重新选择');
      }
      for (final item in selected) {
        final file = await _sharedCopy(item['path'], item['name']);
        final stat = await file.stat();
        if (stat.type != FileSystemEntityType.file ||
            stat.size != item['size']) {
          throw const FormatException('分享副本已变化，请重新分享');
        }
        item['time'] = stat.modified.millisecondsSinceEpoch;
      }
      if (targets.any((key) => !_canChatWith(key))) {
        throw const FormatException('请选择已配对的设备');
      }
      if (!dismiss && _chats != null) {
        return await _sendToChats(selected, targets);
      }
      if (targets.contains(id)) throw const FormatException('本机聊天存储不可用');
      final batch = randomKey();
      final queues = <List<Json>>[];
      for (final target in targets) {
        final queue = <Json>[];
        for (final item in selected) {
          final job = _outgoing(target, {...item, 'path': item['name']}, batch);
          job['sharedRef'] = item['path'];
          job['path'] = 'SyncDeskSend-${job['key']}/${item['name']}';
          queue.add(job);
        }
        queues.add(queue);
      }
      for (final item in selected) {
        _claimedShares[item['path']] = item['name'];
      }
      try {
        await _commitJobs(queues.expand((queue) => queue));
      } catch (_) {
        for (final ref in paths) {
          _claimedShares.remove(ref);
        }
        rethrow;
      }
      for (final queue in queues) {
        unawaited(_sendBatch(queue));
      }
      if (dismiss) await _collectShares();
      return {'count': targets.length * paths.length, 'batch': batch};
    } finally {
      _processingShares = false;
    }
  }

  // The transfer queue and claims are in encrypted settings. Journal the
  // SQLite insert in the same save so a crash between the two stores cannot
  // discard a local note, duplicate the import, or lose an outgoing message.
  void _finishChatImport() {
    final rows = settings['pendingChatImport'];
    if (rows == null) return;
    _store.putBatch(List<Json>.from(rows));
    settings.remove('pendingChatImport');
    _saveSoon();
  }

  Future<Json> _sendToChats(
    List<Json> items,
    Set<String> targets, {
    Json? forwarded,
  }) async {
    _finishChatImport();
    final batch = randomKey();
    final rows = <Json>[];
    final queues = <String, List<Json>>{};
    final copies = <File>[];
    try {
      // One immutable copy per file, even for mixed local/remote groups.
      // An expired Android grant or deletion of the original conversation
      // must never interrupt delivery or expose a replacement file.
      await _duringTransfer(() async {
        for (final item in items) {
          final file = forwarded == null
              ? await _sharedCopy(item['path'], item['name'])
              : await _chatContent(forwarded);
          if (forwarded != null) {
            final stat = await file.stat();
            if (stat.type != FileSystemEntityType.file ||
                stat.size != forwarded['size'] ||
                forwarded['mine'] == true &&
                    stat.modified.millisecondsSinceEpoch != forwarded['time']) {
              throw const FormatException('原附件已更改、移动或删除');
            }
          }
          final token = randomKey();
          await _fileDirectory(id, token);
          final path = joinPath('$id/$token', item['name']);
          final copy = File(await _chatFiles.resolve(path));
          await _chatFiles.write(path, file.openRead(), item['size']);
          copies.add(copy);
          if (forwarded?['digest'] != null &&
              await fileSha256(copy.path) != forwarded?['digest']) {
            throw const FormatException('原附件已更改，无法转发');
          }
          item['localAttachment'] = token;
          item['time'] = (await copy.lastModified()).millisecondsSinceEpoch;
        }
      });
      if (forwarded != null) {
        _forwardSource(forwarded['peer'], forwarded['id']);
      }
      if (_stopping || targets.any((peer) => !_canChatWith(peer))) {
        throw const FormatException('会话已变更，请重新选择设备');
      }
      for (final peer in targets) {
        for (final item in items) {
          final String ref = item['localAttachment'];
          var token = ref;
          if (peer != id) {
            final task = _outgoing(peer, {
              ...item,
              'path': item['name'],
            }, batch);
            task.addAll({
              'chat': true,
              'sharedRef': ?item['path'],
              if (item['forwardAfter'] != null) 'forwarded': true,
              'forwardAfter': ?item['forwardAfter']?[peer],
            });
            (queues[peer] ??= []).add(task);
            token = task['key'];
          }
          rows.add(_outgoingFileRow(peer, token, item, localAttachment: ref));
        }
      }
      settings['pendingChatImport'] = rows;
      if (forwarded == null) {
        for (final item in items) {
          _claimedShares[item['path']] = item['name'];
        }
      }
      await _commitJobs(queues.values.expand((queue) => queue));
    } catch (_) {
      settings.remove('pendingChatImport');
      if (forwarded == null) {
        for (final item in items) {
          _claimedShares.remove(item['path']);
        }
      }
      for (final file in copies) {
        try {
          await file.delete();
          await file.parent.delete();
        } on FileSystemException {
          // Never remove anything outside the new, per-file directory.
        }
      }
      rethrow;
    }
    _finishChatImport();
    for (final queue in queues.values) {
      unawaited(_sendBatch(queue));
    }
    if (forwarded == null) await _collectShares();
    return {
      'count': rows.length,
      'saved': targets.contains(id) ? items.length : 0,
      'batch': batch,
    };
  }

  // Retain one copy for the entire group. Commit final states before unlinking
  // so interrupted cleanup can be retried on the next foreground snapshot.
  Future<void> _collectShares() {
    if (_sharedInbox == null || _claimedShares.isEmpty) return Future.value();
    // Receipts, cancellation, and polling can arrive in the same frame.
    // Re-evaluate the last reference after any previous cleanup finishes.
    return _reclaimShares = _reclaimShares
        .then((_) => _releaseCopies())
        .catchError((Object _) {
          // Never report a failed delivery solely because local deletion failed.
          // Keep the claim for retry on the next snapshot, including at restart.
        });
  }

  Future<void> _releaseCopies() async {
    if (_claimedShares.isEmpty) return;
    final done = _claimedShares.keys.toSet();
    for (final task in _tasks.where(_activeTask)) {
      // Pre-chat jobs still read directly from the original private inbox.
      // Chat jobs have already persisted their own durable copy.
      if (task['chat'] != true) done.remove(task['sharedRef']);
    }
    if (done.isEmpty) return;
    await persist();
    for (final ref in done) {
      final name = _claimedShares[ref];
      if (name is! String) continue;
      final file = await _sharedCopy(ref, name);
      try {
        await file.delete();
      } on FileSystemException {
        if (await file.exists()) continue;
      }
      _claimedShares.remove(ref);
      _saveSoon();
    }
  }
}
