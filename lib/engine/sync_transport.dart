part of 'desk.dart';

String _syncPath(dynamic value, {bool root = false}) {
  if (value is! String || value.length > 4096) {
    throw const FormatException('同步路径无效');
  }
  if (value.isEmpty && root) return '';
  final parts = value.split('/');
  if (parts.length > 125) throw const FormatException('目录层级过深');
  for (final part in parts) {
    checkedName(part);
  }
  return value;
}

String _under(String root, String path) => root.isEmpty ? path : '$root/$path';

Json _syncMeta(Json item) {
  final dir = item['dir'],
      size = item['size'],
      time = item['time'],
      hash = item['hash'];
  if (dir is! bool ||
      size is! int ||
      size < 0 ||
      time is! int ||
      (dir ? hash != '' || size != 0 : !validId(hash))) {
    throw const FormatException('同步清单包含无效的文件信息');
  }
  return {'dir': dir, 'size': size, 'time': time, 'hash': hash};
}

extension _SyncTransport on Desk {
  Future<void> _verifyFolder(Share target, String root) async {
    final path = await target.resolve(root, allowRoot: true);
    checkSyncEntry(path);
    if (!await Directory(path).exists()) {
      throw const FormatException('所选同步目录已移动、删除或不可访问，请恢复目录或重新建任务');
    }
  }

  Future<void> _verifyMissing(
    Share target,
    String root,
    String relative,
  ) async {
    await _verifyFolder(target, root);
    final path = await target.resolve(_under(root, relative));
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const FormatException('已删除的文件重新出现，正在重新检查');
    }
    // A failed stat alone can also mean permission denied. Require a
    // readable ancestor whose directory listing confirms the missing name.
    var child = path;
    final base = await target.resolve(root, allowRoot: true);
    while (p.isWithin(base, child)) {
      final parent = Directory(p.dirname(child));
      if (await parent.exists()) {
        checkSyncEntry(parent.path);
        await for (final item in parent.list(followLinks: false)) {
          if (p.equals(item.path, child)) {
            throw const FormatException('无法确认文件已删除');
          }
        }
        return;
      }
      child = parent.path;
    }
    throw const FormatException('同步目录不可访问，未同步删除');
  }

  Future<void> _serveSync(HttpRequest q, String peer, bool writable) async {
    final target = share;
    final generation = _generation;
    final upload = q.method == 'PUT';
    final index = q.uri.path == '/sync-index';
    if (q.method != 'POST' && !(upload && !index)) {
      throw const FormatException('同步请求无效');
    }
    final input = upload
        ? jsonDecode(
                utf8.decode(
                  base64Url.decode(q.headers.value('x-sync-meta') ?? ''),
                ),
              )
              as Json
        : await body(q, limit: 32768);
    final scope = input['shareId'];
    if (!validId(scope)) throw const FormatException('缺少同步目录标识');
    void guard() {
      if (!active ||
          _stopping ||
          _generation != generation ||
          share != target ||
          !trusted.containsKey(peer)) {
        throw const FormatException('设备连接已暂停');
      }
      _checkScope(scope);
      if (!index && (!writable || trusted[peer]?['write'] != true)) {
        throw const FormatException('对方未开启远程写入');
      }
    }

    guard();
    final root = _syncPath(input['root'], root: true);
    if (index) {
      if (input['probe'] == true) {
        await _verifyFolder(target, root);
        guard();
        if (input['write'] == true && !writable) {
          throw const FormatException('请先在对方设备上允许本机管理文件');
        }
        _checkDuplicate(
          peer,
          root,
          _syncPath(input['otherRoot'], root: true),
          fromPeer: true,
        );
        reply(q.response, {'ok': true});
      } else if (input['missing'] != null) {
        await _verifyMissing(target, root, _syncPath(input['missing']));
        guard();
        reply(q.response, {'absent': true});
      } else {
        _checkDuplicate(
          peer,
          root,
          _syncPath(input['otherRoot'], root: true),
          fromPeer: true,
        );
        final listing = await _syncIndex.scan(
          target,
          root,
          cursor: input['cursor'],
          force: input['force'] == true,
        );
        guard();
        reply(q.response, {...listing, 'shareId': scope});
      }
      return;
    }
    if (upload != (input['action'] == 'write')) {
      throw const FormatException('同步写入方式无效');
    }
    await _duringTransfer(() async {
      final result = await _applyHere(
        input,
        _writerId(peer),
        guard,
        bytes: upload ? q.timeout(const Duration(seconds: 35)) : null,
        length: upload ? q.contentLength : null,
      );
      guard();
      reply(q.response, result);
    });
  }

  Future<Json> _applyHere(
    Json input,
    String owner,
    void Function() guard, {
    Stream<List<int>>? bytes,
    int? length,
  }) async {
    final action = input['action'], key = input['key'];
    if (!validId(key)) throw const FormatException('同步任务无效');
    final target = share;
    final path = _syncPath(input['path']);
    final root = _syncPath(input['root'], root: true);
    final dest = _under(root, path);
    if (action != 'cancel') {
      await _verifyFolder(target, root);
      if (_usesTarget(id, dest)) throw const ResumeBusy();
    }
    guard();
    final source = input['source'] == null ? null : _syncMeta(input['source']);
    final expected = input['expected'] == null
        ? null
        : _syncMeta(input['expected']);
    final int offset = input['offset'] ?? 0;
    if (action == 'write' &&
        (source == null || length != source['size'] - offset)) {
      throw const FormatException('传输长度与同步版本不一致');
    }
    Future<Json> apply(String op, {int start = 0, Stream<List<int>>? stream}) =>
        applySyncChange(
          target,
          dest,
          action: op,
          key: key,
          owner: owner,
          expected: expected,
          source: source,
          bytes: stream,
          offset: start,
          guard: guard,
        );
    final Json result;
    if (action == 'clone') {
      // Preserve the losing version locally before replacing the original.
      if (expected != null || source == null) {
        throw const FormatException('冲突副本参数无效');
      }
      final original = _under(root, _syncPath(input['original']));
      try {
        final position = await apply('offset');
        final int start = position['offset'];
        final file = File(await target.resolve(original));
        result = await apply(
          'write',
          start: start,
          stream: start == source['size']
              ? const Stream.empty()
              : file.openRead(start),
        );
      } catch (_) {
        // A local backup is not an in-flight network transfer. Its partial
        // data must not outlive an aborted conflict resolution.
        try {
          await applySyncChange(
            target,
            dest,
            action: 'cancel',
            owner: owner,
            key: key,
            guard: () {},
          );
        } catch (_) {}
        rethrow;
      }
    } else {
      result = await apply(action, start: offset, stream: bytes);
    }
    if (action != 'offset' && action != 'cancel' && target == share) {
      _syncIndex.invalidate(target, dest);
      if (expected != null) {
        _clearLocation(dest);
        _saveSoon();
      }
    }
    return result;
  }

  Future<Json> _syncApply(
    _SyncJob job,
    bool local,
    Json data,
    void Function() guard, {
    Stream<List<int>>? bytes,
    int? length,
  }) async {
    guard();
    final input = <String, dynamic>{
      'shareId': local ? job.config['shareId'] : job.config['peerShare'],
      'root': local ? job.localPath : job.remotePath,
      ...data,
    };
    final Json result;
    if (local) {
      result = await _applyHere(
        input,
        job.peer,
        guard,
        bytes: bytes,
        length: length,
      );
    } else if (bytes == null) {
      result = await remote(job.peer, 'sync-apply', input);
    } else {
      result = await body(
        await request(
          job.peer,
          'sync-apply',
          stream: bytes,
          length: length,
          headers: {
            'x-sync-meta': base64Url.encode(utf8.encode(jsonEncode(input))),
          },
        ),
      );
    }
    guard();
    return result;
  }

  // No full-file buffering on the sender or receiver. The receiving journal
  // authenticates its own prefix and checks the complete SHA-256 before publish.
  Stream<List<int>> _syncBytes(
    _SyncJob job,
    SyncStep step,
    int offset,
    void Function() guard,
  ) async* {
    guard();
    final size = step.source!['size'] as int;
    if (offset == size) return;
    final Stream<List<int>> stream;
    if (step.toLocal) {
      final response = await request(
        job.peer,
        'file',
        path: _under(job.remotePath, step.path),
        range: offset == 0 ? null : 'bytes=$offset-',
        headers: {
          'x-sync-time': step.source!['time'].toString(),
          'x-sync-share': job.config['peerShare'],
        },
      );
      if (response.statusCode != (offset == 0 ? 200 : 206) ||
          response.contentLength != size - offset) {
        await response.listen(null).cancel();
        throw const FormatException('同步来源已更改，请重试');
      }
      stream = response.timeout(const Duration(seconds: 35));
    } else {
      final file = File(await share.resolve(_under(job.localPath, step.path)));
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file ||
          stat.size != size ||
          stat.modified.millisecondsSinceEpoch != step.source!['time']) {
        throw const FormatException('同步来源已更改，请重试');
      }
      stream = file.openRead(offset);
    }
    await for (final chunk in stream) {
      guard();
      yield chunk;
      job.fileBytes += chunk.length;
    }
  }

  String _stepKey(
    _SyncJob job,
    SyncStep step,
    String path,
    String action,
    Json? source,
  ) => fingerprint(
    utf8.encode(
      jsonEncode([
        job.id,
        step.toLocal,
        path,
        action,
        syncVersion(source),
        source?['time'],
        syncVersion(step.expected),
      ]),
    ),
  );

  Future<void> _cancelPart(
    _SyncJob job,
    Json part,
    void Function() guard,
  ) async {
    await _syncApply(job, part['local'], {
      'action': 'cancel',
      'path': part['path'],
      'key': part['key'],
    }, guard);
    job.config.remove('part');
    _folderStore.save(job.config);
  }

  Future<void> _runStep(
    _SyncJob job,
    SyncStep step,
    void Function() guard,
  ) async {
    final local = step.toLocal;
    final backup = step.backup;
    final losing = local ? job.local : job.remote;
    if (backup != null && losing.files[backup] == null) {
      await _syncApply(job, local, {
        'action': 'clone',
        'source': step.expected,
        'path': backup,
        'original': step.path,
        'key': _stepKey(job, step, backup, 'clone', step.expected),
      }, guard);
    }
    final key = _stepKey(job, step, step.path, step.action, step.source);
    final input = <String, dynamic>{
      'path': step.path,
      'key': key,
      'expected': ?step.expected,
      'source': ?step.source,
    };
    if (step.action == 'trash') {
      // A vanished mount, an expired cursor or a recreated source is never
      // evidence of deletion. Recheck the absence before each removal.
      if (local) {
        final result = await remote(job.peer, 'sync-index', {
          'shareId': job.config['peerShare'],
          'root': job.remotePath,
          'missing': step.path,
        });
        if (result['absent'] != true) {
          throw const FormatException('无法确认来源是否已删除');
        }
      } else {
        await _verifyMissing(share, job.localPath, step.path);
      }
    }
    if (step.action != 'write') {
      await _syncApply(job, local, {...input, 'action': step.action}, guard);
      return;
    }
    final previous = job.config['part'];
    if (previous != null && previous['key'] != key) {
      await _cancelPart(job, previous, guard);
    }
    job.config['part'] = {'key': key, 'local': local, 'path': step.path};
    _folderStore.save(job.config);
    final pos = await _syncApply(job, local, {
      ...input,
      'action': 'offset',
    }, guard);
    final start = pos['offset'];
    final int size = step.source!['size'];
    if (start is! int || start < 0 || start > size) {
      throw const FormatException('无效的同步续传位置');
    }
    job.fileBytes = job.resumedAt = start;
    await _syncApply(
      job,
      local,
      {...input, 'action': 'write', 'offset': start},
      guard,
      bytes: _syncBytes(job, step, start, guard),
      length: size - start,
    );
    job.config.remove('part');
  }
}
