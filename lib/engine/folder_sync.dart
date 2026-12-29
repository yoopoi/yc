part of 'desk.dart';

/// A peer cursor is useful for fetching changes, but never replaces the
/// durable last-agreed versions. Rebuild both views on restart.
class _SyncView {
  String? cursor;
  Map<String, Json> files = {};

  bool merge(Json response) {
    final next = response['cursor'];
    if (next is! String || next.isEmpty || next.length > 100) {
      throw const FormatException('同步清单版本无效');
    }
    final full = response['entries'] is List;
    if (!full &&
        (cursor == null ||
            response['removed'] is! List ||
            response['upserts'] is! List)) {
      throw const FormatException('未取得完整的同步目录');
    }
    final updates = (full ? response['entries'] : response['upserts']) as List;
    final removed = full ? const [] : response['removed'] as List;
    if (!full && updates.isEmpty && removed.isEmpty) {
      cursor = next;
      return false;
    }
    final entries = full ? <String, Json>{} : Map.of(files);
    for (final path in removed) {
      entries.remove(_syncPath(path));
    }
    final seen = <String>{};
    for (final raw in updates) {
      final path = _syncPath(raw['path']);
      if (!seen.add(path)) throw const FormatException('同步目录包含重复路径');
      entries[path] = _syncMeta(raw as Json);
    }
    if (entries.length > 10000) throw const FormatException('同步目录超过一万项');
    for (final path in entries.keys) {
      final slash = path.lastIndexOf('/');
      if (slash != -1 && entries[path.substring(0, slash)]?['dir'] != true) {
        throw const FormatException('目录层级不完整，已停止本轮同步');
      }
    }
    cursor = next;
    files = entries;
    return true;
  }
}

class _SyncJob {
  _SyncJob(this.config, this.known);
  final Json config;
  final Map<String, Versions> known;
  final local = _SyncView(), remote = _SyncView();
  String get id => config['id'];
  String get peer => config['peer'];
  String get mode => config['mode'];
  String get localPath => config['localPath'];
  String get remotePath => config['remotePath'];
  bool get paused => config['paused'] == true;
  Json get choices => config['choices'];
  Future<void>? running;
  int epoch = 0, done = 0, total = 0, next = 0;
  String? currentPath;
  int fileBytes = 0, fileSize = 0, resumedAt = 0;
  bool force = true, dirty = true;
  String status = 'offline';
  String? error;
  Map<String, Json> conflicts = {};
  Json snapshot() => {
    ...Json.from(config)
      ..remove('part')
      ..remove('choices'),
    'done': done,
    'total': total,
    if (status == 'syncing' && currentPath != null) ...{
      'currentPath': currentPath,
      'fileBytes': fileBytes,
      'fileSize': fileSize,
      'resumedAt': resumedAt,
    },
    'status': paused ? 'paused' : status,
    'error': ?error,
    'conflicts': conflicts.values.toList(),
  };
}

extension _Folders on Desk {
  void _restoreSync() {
    for (final row in _folderStore.jobs()) {
      final key = row['id'] as String;
      if (!trusted.containsKey(row['peer'])) {
        _folderStore.remove(key);
        continue;
      }
      _syncJobs[key] = _SyncJob(row, _folderStore.load(key));
    }
  }

  void _suspendSync() {
    _syncTimer?.cancel();
    _syncTimer = null;
    _syncIndex.clear();
    for (final job in _syncJobs.values) {
      job.epoch++;
      job.status = 'offline';
      job.force = true;
      job.next = 0;
    }
  }

  void _forgetSync(String peer) {
    for (final job in _syncJobs.values.where((j) => j.peer == peer).toList()) {
      job.epoch++;
      _syncJobs.remove(job.id);
      _folderStore.remove(job.id);
      unawaited(_dropPart(job));
    }
  }

  Future<void> _dropPart(_SyncJob job) async {
    await job.running;
    final part = job.config['part'];
    if (part == null || _stopping || _scope(id) != job.config['shareId']) {
      return;
    }
    try {
      await _syncApply(job, part['local'], {
        'action': 'cancel',
        'path': part['path'],
        'key': part['key'],
      }, () {});
    } catch (_) {
      // An offline peer may retain private checkpoints. Never remove a
      // published file, or retry cleanup against a different share.
    }
  }

  void _checkDuplicate(
    String peer,
    String local,
    String remote, {
    bool fromPeer = false,
  }) {
    bool overlaps(String a, String b) {
      a = a.toLowerCase();
      b = b.toLowerCase();
      return a == b ||
          a.isEmpty ||
          b.isEmpty ||
          a.startsWith('$b/') ||
          b.startsWith('$a/');
    }

    for (final job in _syncJobs.values) {
      if (job.peer != peer || job.config['shareId'] != _scope(id)) continue;
      if (overlaps(job.localPath, local) || overlaps(job.remotePath, remote)) {
        throw FormatException(
          fromPeer ? '对方已管理重叠的同步目录，请只在一端创建任务' : '这两台设备已有重叠的同步目录，请先解除原任务',
        );
      }
    }
  }

  void _capability(String peer, String mode) {
    final stats = peers[peer]?['stats'];
    if (stats?['folderSync'] != true) {
      throw const FormatException('请将双方更新至支持文件夹同步的版本');
    }
    if (mode != 'pull' && stats?['writable'] != true) {
      throw const FormatException('请在对方设备的设备详情中允许本机管理文件');
    }
  }

  Future<Json> _syncRpc(String op, Json args) async {
    if (op == 'syncCreate') {
      final peer = args['peer'], mode = args['mode'];
      if (!validId(peer) ||
          !trusted.containsKey(peer) ||
          peers[peer]?['online'] != true) {
        throw const FormatException('请先连接已配对的设备');
      }
      if (!const {'both', 'push', 'pull'}.contains(mode)) {
        throw const FormatException('同步方向无效');
      }
      final local = _syncPath(args['localPath'], root: true);
      final other = _syncPath(args['remotePath'], root: true);
      final scope = _scope(id), remoteScope = _scope(peer);
      _checkScope(args['shareId']);
      _checkScope(args['peerShare'], peer);
      _capability(peer, mode);
      if (scope == null || remoteScope == null) {
        throw const FormatException('请刷新设备信息后再试');
      }
      _checkDuplicate(peer, local, other);
      await _verifyFolder(share, local);
      final probe = await remote(peer, 'sync-index', {
        'root': other,
        'otherRoot': local,
        'probe': true,
        'shareId': remoteScope,
        'write': mode != 'pull',
      });
      if (probe['ok'] != true ||
          !active ||
          _stopping ||
          !trusted.containsKey(peer)) {
        throw const FormatException('无法验证所选设备和目录');
      }
      _checkScope(scope);
      _checkScope(remoteScope, peer);
      _checkDuplicate(peer, local, other);
      final job = _SyncJob({
        'id': randomKey(),
        'peer': peer,
        'peerName': peers[peer]!['name'],
        'localPath': local,
        'remotePath': other,
        'mode': mode,
        'deletes': args['deletes'] == true,
        'shareId': scope,
        'peerShare': remoteScope,
        'paused': false,
        'choices': <String, dynamic>{},
        'copied': 0,
        'deleted': 0,
        'lastSync': 0,
      }, {});
      _folderStore.save(job.config);
      _syncJobs[job.id] = job;
      _scheduleSync();
      return {'id': job.id};
    }
    final job = _syncJobs[args['id']];
    if (job == null) throw const FormatException('同步任务已解除');
    if (op == 'syncRemove') {
      _folderStore.remove(job.id);
      _syncJobs.remove(job.id);
      job.epoch++;
      unawaited(_dropPart(job));
      return {};
    }
    if (op == 'syncPause') {
      if (args['paused'] is! bool) throw const FormatException('暂停状态无效');
      job.epoch++;
      job.config['paused'] = args['paused'];
      job.status = job.paused ? 'paused' : 'scanning';
    } else if (op == 'syncResolve') {
      final path = _syncPath(args['path']);
      final conflict = job.conflicts[path];
      final choice = args['choice'];
      if (conflict == null || conflict['token'] != args['token']) {
        throw const FormatException('冲突版本已变化，请重新检查');
      }
      if (conflict['manual'] == true ||
          !const {'local', 'remote', 'both', 'ignore'}.contains(choice) ||
          choice == 'local' && job.mode == 'pull' ||
          choice == 'remote' && job.mode == 'push' ||
          choice == 'both' && conflict['canKeepBoth'] != true) {
        throw const FormatException('不能用此方式处理当前冲突');
      }
      job.choices[path] = {'token': conflict['token'], 'choice': choice};
    } else if (job.paused) {
      throw const FormatException('请先继续同步');
    }
    _folderStore.save(job.config);
    job.force = true;
    job.next = 0;
    _scheduleSync();
    return {};
  }

  void _scheduleSync() {
    if (!active || _stopping) return;
    _syncTimer?.cancel();
    _syncTimer = null;
    bool needed = false;
    for (final job in _syncJobs.values) {
      if (job.paused) continue;
      needed = true;
      if (job.running != null || job.next > now) continue;
      if (peers[job.peer]?['online'] != true) {
        job.status = 'offline';
        job.force = true;
        continue;
      }
      job.running = _syncOnce(job).whenComplete(() {
        job.running = null;
      });
    }
    if (needed) {
      _syncTimer = Timer(
        Duration(milliseconds: savingPower ? 5000 : 1500),
        _scheduleSync,
      );
    }
  }

  void _commitSync(_SyncJob job, Map<String, Versions> versions) {
    for (final key in versions.keys) {
      job.choices.remove(key);
    }
    _folderStore.commit(job.config, versions);
    versions.forEach((key, value) {
      if (value == (null, null)) {
        job.known.remove(key);
      } else {
        job.known[key] = value;
      }
    });
  }

  Future<void> _syncOnce(_SyncJob job) async {
    final epoch = job.epoch;
    final force = job.force;
    job.force = false;
    void guard() {
      if (!active ||
          _stopping ||
          job.epoch != epoch ||
          job.paused ||
          !trusted.containsKey(job.peer) ||
          peers[job.peer]?['online'] != true) {
        throw const FormatException('设备连接已暂停');
      }
      _checkScope(job.config['shareId']);
      _checkScope(job.config['peerShare'], job.peer);
      _capability(job.peer, job.mode);
    }

    try {
      guard();
      if (force) job.status = 'scanning';
      job.error = null;
      final pair = await Future.wait([
        _syncIndex.scan(
          share,
          job.localPath,
          cursor: job.local.cursor,
          force: force,
        ),
        remote(job.peer, 'sync-index', {
          'shareId': job.config['peerShare'],
          'root': job.remotePath,
          'otherRoot': job.localPath,
          'cursor': ?job.remote.cursor,
          'force': force,
        }),
      ]);
      guard();
      if (pair[1]['shareId'] != job.config['peerShare']) {
        throw const FormatException('对方共享目录已更换，请重新创建同步任务');
      }
      final local = job.local.merge(pair.first);
      final other = job.remote.merge(pair.last);
      if (!local && !other && !force && !job.dirty) {
        job.status = job.conflicts.isEmpty ? 'idle' : 'conflict';
        return;
      }
      job.dirty = true;
      final plan = FolderPlan(
        local: job.local.files,
        remote: job.remote.files,
        known: job.known,
        mode: job.mode,
        deletes: job.config['deletes'] == true,
        choices: job.choices,
      );
      job.conflicts = plan.conflicts;
      job.choices.removeWhere(
        (path, value) =>
            plan.conflicts.containsKey(path) &&
            plan.conflicts[path]!['token'] != value['token'],
      );
      job.done = 0;
      job.total = plan.steps.length;
      if (plan.acknowledged.isNotEmpty) _commitSync(job, plan.acknowledged);
      // Keep the verified prefix of an interrupted transfer even if a new
      // file now sorts ahead of it. Parent creation stays before file writes.
      final part = job.config['part'];
      if (part != null) {
        final pos = plan.steps.indexWhere(
          (step) =>
              step.action == 'write' &&
              part['key'] ==
                  _stepKey(job, step, step.path, step.action, step.source),
        );
        if (pos == -1) {
          await _cancelPart(job, part, guard);
        } else if (pos > 0) {
          final resume = plan.steps.removeAt(pos);
          final parents = plan.steps
              .where(
                (s) =>
                    s.action == 'mkdir' &&
                    s.toLocal == resume.toLocal &&
                    resume.path.startsWith('${s.path}/'),
              )
              .toList();
          plan.steps.removeWhere(parents.contains);
          plan.steps.insertAll(0, [...parents, resume]);
        }
      }
      if (plan.steps.isNotEmpty) job.status = 'syncing';
      for (final step in plan.steps) {
        guard();
        job.currentPath = step.path;
        job.fileSize = step.source?['size'] ?? 0;
        job.fileBytes = job.resumedAt = 0;
        await _duringTransfer(() => _runStep(job, step, guard));
        guard();
        if (step.action == 'trash') job.config['deleted']++;
        if (step.action == 'write') job.config['copied']++;
        _commitSync(job, {step.path: step.result});
        job.done++;
        job.currentPath = null;
      }
      if (job.config['part'] != null) {
        await _cancelPart(job, job.config['part'], guard);
      }
      guard();
      job.dirty = false;
      job.status = job.conflicts.isEmpty ? 'idle' : 'conflict';
      job.config['lastSync'] = now;
      _folderStore.save(job.config);
    } catch (e) {
      if (epoch != job.epoch || _stopping) return;
      job.dirty = true;
      job.force = true;
      job.next = now + (_temporary(e) ? 1400 : 3500);
      job.status = _temporary(e) ? 'offline' : 'error';
      job.error = message(e);
    }
  }
}
