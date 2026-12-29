part of 'desk.dart';

final _dropToken = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  caseSensitive: false,
);

const _decisionLifetime = 10 * 60 * 1000;

// Keep external paths and the one-use capability entirely inside the engine
// while the user decides. A dialog cannot change a source, folder or filename.
class _DropPlan {
  _DropPlan(this.root, this.at, this.move, this.offer);
  final Share root;
  final int at;
  final bool move;
  final Json? offer;
  final jobs = <Json>[];
  final origins = <String, String>{};
  final conflicts = <int, Json>{};
  String get target => jobs.first['to'];
  String get folder => jobs.first['folder'];
  String get batch => jobs.first['batch'];
}

Json _fileInfo(Json entry) => {
  for (final key in ['name', 'dir', 'size', 'time']) key: entry[key],
};

Future<String> _alternateName(
  Json item,
  Set<String> reserved,
  String Function(String) canonical,
  String? localDir,
) async {
  final String name = item['name'];
  final dot = item['dir'] == true ? -1 : name.lastIndexOf('.');
  final extension = dot > 0 && name.length - dot < 220
      ? name.substring(dot)
      : '';
  final base = name.substring(0, name.length - extension.length);
  for (var i = 2; ; i++) {
    final suffix = ' ($i)$extension';
    var stem = base;
    if (stem.length + suffix.length > 245) {
      var end = 245 - suffix.length;
      if (stem.codeUnitAt(end - 1) >> 10 == 0x36) end--;
      stem = stem.substring(0, end);
    }
    final candidate = checkedName('$stem$suffix');
    if (!reserved.add(canonical(candidate))) continue;
    if (localDir == null ||
        await FileSystemEntity.type(
              p.join(localDir, candidate),
              followLinks: false,
            ) ==
            FileSystemEntityType.notFound) {
      return candidate;
    }
  }
}

extension _Drops on Desk {
  // This dictionary goes to the encrypted local settings, never to a snapshot,
  // task, peer request or receipt. Remove the capability on completion/cancel.
  Json get _dropOrigins => settings['dropOrigins'] ??= <String, dynamic>{};

  DropSource? _dropSource(Json task) {
    if (task['external'] != true) return null;
    final value = _dropOrigins[task['key']];
    if (task['from'] != id || value is! String) {
      throw const FormatException('请从资源管理器重新拖入文件');
    }
    final reader = DropSource(value);
    if (reader.name != task['path']) throw const FormatException('拖入来源无效');
    _checkDropBoundary(reader.source);
    return reader;
  }

  void _checkDropBoundary(String path) {
    final chat = _chatRoot;
    if (chat != null &&
        (p.equals(chat, path) ||
            p.isWithin(chat, path) ||
            p.isWithin(path, chat))) {
      throw const FormatException('不能拖入聊天存储目录');
    }
  }

  void _canDrop(String device, {bool write = false}) {
    if (device == id) return;
    final peer = peers[device];
    if (!trusted.containsKey(device) || peer?['online'] != true) {
      throw const FormatException('设备已离线或未配对');
    }
    if (write && peer?['stats']?['writable'] != true) {
      throw const FormatException('目标设备只读，请先允许远程写入');
    }
  }

  /// A copy, never a move. Validate the entire selection before committing a
  /// single batch, then let the normal transfer journal handle each target.
  Future<Json> _dropTransfer(
    Json args, {
    bool move = false,
    Json? offer,
  }) async {
    final to = args['to'], folder = args['folder'] ?? '';
    if (!validId(to) || folder is! String) {
      throw const FormatException('目标目录无效');
    }
    if (folder.isNotEmpty) {
      for (final part in folder.split('/')) {
        checkedName(part);
      }
    }
    _canDrop(to, write: true);
    _checkScope(args['toShare'], to);
    final targetScope = _scope(to);
    final destination = share;
    final token = args['token'], items = args['items'];
    final List raw;
    if (token != null) {
      if (platform != 'Windows' ||
          token is! String ||
          !_dropToken.hasMatch(token) ||
          items != null) {
        throw const FormatException('拖入凭据无效');
      }
      final claimed = await native('claimDrop', {'token': token});
      if (claimed is! List || claimed.any((value) => value is! String)) {
        throw const FormatException('拖入已过期，请重试');
      }
      raw = claimed;
    } else if (items is List) {
      raw = items;
    } else {
      throw const FormatException('请选择要复制的文件或文件夹');
    }
    if (raw.isEmpty || raw.length > 512) {
      throw const FormatException('每次可拖入 1 到 512 项');
    }
    final batch = randomKey();
    final plan = _DropPlan(destination, now, move, offer);
    final jobs = plan.jobs;
    final origins = plan.origins;
    final windows = (to == id ? platform : peers[to]?['platform']) == 'Windows';
    String canonical(String path) => windows ? path.toLowerCase() : path;
    final localDir = to == id
        ? await share.resolve(folder, allowRoot: true)
        : null;
    if (localDir != null && !await Directory(localDir).exists()) {
      throw const FormatException('目标目录已移动或删除');
    }
    bool protectsSource(String name) {
      for (final job in jobs) {
        if (job['from'] != to) continue;
        final ext = origins[job['key']];
        final source = canonical(ext ?? job['path']);
        final path = canonical(
          ext == null ? joinPath(folder, name) : p.join(localDir!, name),
        );
        if (source == path ||
            source.startsWith('$path${ext == null ? '/' : p.separator}')) {
          return true;
        }
      }
      return false;
    }

    for (final value in raw) {
      final String from;
      final Json item;
      final key = randomKey();
      if (token != null) {
        final reader = DropSource(value);
        _checkDropBoundary(reader.source);
        from = id;
        item = await reader.describe();
        origins[key] = reader.source;
      } else {
        if (value is! Map ||
            !validId(value['device']) ||
            value['path'] is! String ||
            value['time'] is! int ||
            value['dir'] is! bool) {
          throw const FormatException('拖入的来源无效');
        }
        from = value['device'];
        if (offer == null) _canDrop(from);
        _checkScope(value['shareId'], from);
        item = normalize(Json.from(value));
      }
      final name = item['name'] as String;
      final target = joinPath(folder, name);
      if (from == to) {
        final source = canonical(origins[key] ?? item['path']);
        final dest = canonical(
          origins.containsKey(key) ? p.join(localDir!, name) : target,
        );
        final separator = origins.containsKey(key) ? p.separator : '/';
        if ((source == dest && (move || args['ask'] != true)) ||
            (item['dir'] && dest.startsWith('$source$separator'))) {
          throw const FormatException('不能复制到原位置或文件夹自身内部');
        }
      }
      jobs.add({
        ...item,
        'key': key,
        'batch': batch,
        'drop': true,
        if (token != null) 'external': true,
        'from': from,
        'to': to,
        'fromShare': ?_scope(from),
        'receipt': ?offer?['receipt'],
        'toShare': ?targetScope,
        'folder': folder,
        'state': 'running',
        'at': now,
        'done': 0,
        'total': item['dir'] == true ? 0 : item['size'],
      });
    }

    _checkPlan(plan);
    // Avoid stat'ing every unrelated file when dragging a single item into
    // a large local directory. A peer can return the directory in one call.
    final existing = <String, Json>{};
    if (localDir == null || (windows && !Platform.isWindows)) {
      for (final entry in await entries(to, folder, scope: targetScope)) {
        existing[canonical(entry['name'])] = entry;
      }
    } else {
      for (final job in jobs) {
        final String name = job['name'];
        final key = canonical(name);
        if (existing.containsKey(key)) continue;
        final path = p.join(localDir, name);
        final type = await FileSystemEntity.type(path, followLinks: false);
        if (type == FileSystemEntityType.notFound) continue;
        final folder = type == FileSystemEntityType.directory;
        if (!folder && type != FileSystemEntityType.file) {
          throw FormatException('无法操作目标中的同名项目「$name」');
        }
        final stat = await FileStat.stat(path);
        if (stat.type != type) throw const FormatException('项目已变更，请重新选择');
        existing[key] = {
          'name': name,
          'size': folder ? 0 : stat.size,
          'dir': folder,
          'time': stat.modified.millisecondsSinceEpoch,
        };
      }
    }
    final occupied = <String, Json>{};
    final activeTargets = <String, Json>{};
    for (final task in _tasks.where(_activeTask)) {
      if (task['chat'] != true &&
          task['to'] == to &&
          canonical(task['folder'] ?? '') == canonical(folder)) {
        activeTargets[canonical(task['name'])] = task;
      }
    }
    final reserved = <String>{
      ...existing.keys,
      ...activeTargets.keys,
      for (final job in jobs) canonical(job['name']),
    };
    for (final (index, job) in jobs.indexed) {
      final name = job['name'] as String;
      final lower = canonical(name);
      final original = existing[lower];
      final earlier = occupied[lower] ?? activeTargets[lower];
      occupied[lower] = job;
      if (original == null && earlier == null) continue;
      if (args['ask'] != true) {
        throw FormatException('目标已有同名项目或选择重复，请先重命名「$name」');
      }
      final replace =
          original != null &&
          earlier == null &&
          (to == id || peers[to]?['stats']?['replace'] == true) &&
          !protectsSource(name) &&
          !_usesTarget(to, joinPath(folder, name));
      plan.conflicts[index] = {
        'index': index,
        ..._fileInfo(job),
        'existing': _fileInfo(original ?? earlier!),
        'canReplace': replace,
        'suggestion': await _alternateName(job, reserved, canonical, localDir),
      };
    }
    _checkPlan(plan);
    if (plan.conflicts.isNotEmpty) {
      _pendingDrops.removeWhere(
        (_, other) => now - other.at > _decisionLifetime,
      );
      if (_pendingDrops.length >= 16) {
        _pendingDrops.remove(_pendingDrops.keys.first);
      }
      final ticket = randomKey();
      _pendingDrops[ticket] = plan;
      return {
        'pending': ticket,
        'count': jobs.length,
        // Isolate mutable Android call arguments/results from the private plan.
        'conflicts': jsonDecode(jsonEncode(plan.conflicts.values.toList())),
      };
    }
    return _enqueueDrop(plan, const {});
  }

  void _checkPlan(_DropPlan plan) {
    if (!identical(share, plan.root) || _stopping) {
      throw const FormatException('共享目录已经切换，请重新拖入');
    }
    _canDrop(plan.target, write: true);
    _checkScope(plan.jobs.first['toShare'], plan.target);
    final offer = plan.offer;
    if (offer != null) {
      // Cancellation leaves an unanswered invitation in place. Re-check its
      // identity on each submission, including after a withdrawal or timeout.
      _expireOffers();
      if (!_offers.contains(offer) || !trusted.containsKey(offer['from'])) {
        throw const FormatException('邀请已失效');
      }
    }
    for (final job in plan.jobs) {
      if (offer == null) _canDrop(job['from']);
      _checkScope(job['fromShare'], job['from']);
    }
  }

  Future<Json> _resolveDrop(Json args) async {
    final plan = _pendingDrops.remove(args['pending']);
    if (args['cancel'] == true) return {'count': 0, 'cancelled': true};
    if (plan == null || now - plan.at > _decisionLifetime) {
      throw const FormatException('冲突处理已过期，请重新选择');
    }
    final options = args['choices'];
    if (options is! Map || options.length != plan.conflicts.length) {
      throw const FormatException('请确认所有同名项目的处理方式');
    }
    return _enqueueDrop(plan, options);
  }

  bool _usesTarget(String target, String path, {bool checkSources = true}) {
    final windows =
        (target == id ? platform : peers[target]?['platform']) == 'Windows';
    String normal(String v) => windows ? v.toLowerCase() : v;
    final root = normal(path);
    bool overlap(String v) {
      final other = normal(v);
      return other == root ||
          root.startsWith('$other/') ||
          other.startsWith('$root/');
    }

    return _tasks.any(
      (t) =>
          _activeTask(t) &&
          t['chat'] != true &&
          (t['to'] == target &&
                  overlap(joinPath(t['folder'] ?? '', t['name'])) ||
              checkSources &&
                  t['from'] == target &&
                  t['external'] != true &&
                  overlap(t['path'])),
    );
  }

  Future<Json> _enqueueDrop(_DropPlan plan, Map choices) async {
    final jobs = <Json>[];
    final origins = <String, String>{};
    for (final (index, job) in plan.jobs.indexed) {
      final conflict = plan.conflicts[index];
      if (conflict != null) {
        switch (choices['$index']) {
          case 'skip':
            continue;
          case 'keep':
            job['name'] = conflict['suggestion'];
          case 'replace' when conflict['canReplace'] == true:
            job['replace'] = Json.from(conflict['existing']);
          default:
            throw const FormatException('请确认同名项目的处理方式，不能覆盖来源或正在传输的项目');
        }
      }
      if (job['external'] == true) {
        origins[job['key']] = plan.origins[job['key']]!;
      }
      jobs.add(job);
    }
    final skipped = plan.jobs.length - jobs.length;
    final offer = plan.offer;
    if (jobs.isEmpty) {
      if (offer != null) {
        _checkPlan(plan);
        await call('answer', {'offer': offer['offer'], 'accept': false});
      }
      return {'count': 0, 'skipped': skipped};
    }
    _checkPlan(plan);
    // No await between these checks and tracking all jobs: a concurrent
    // answer to another dialog cannot reserve the same destination.
    for (final job in jobs) {
      if (_usesTarget(
        plan.target,
        joinPath(plan.folder, job['name']),
        checkSources: job['replace'] != null,
      )) {
        throw const FormatException('目标项目正在传输，请稍后重试');
      }
      job['at'] = now;
    }
    if (plan.move) {
      final job = jobs.single;
      final data = <String, dynamic>{
        'action': 'moveChecked',
        'path': job['path'],
        'item': _fileInfo(job),
        'target': joinPath(plan.folder, job['name']),
        'shareId': ?job['toShare'],
        'replace': ?job['replace'],
      };
      if (plan.target == id) {
        await _moveChecked(data);
      } else {
        await remote(plan.target, 'change', data);
      }
      return {'count': 1, 'moved': true, 'skipped': 0};
    }
    if (offer != null) _offers.remove(offer);
    if (origins.isNotEmpty) _dropOrigins.addAll(origins);
    for (final job in jobs) {
      _track(job);
    }
    try {
      await _commitJobs(jobs);
    } catch (_) {
      if (offer != null &&
          trusted.containsKey(offer['from']) &&
          !_withdrawn.containsKey("${offer['from']}/${offer['receipt']}")) {
        _offers.insert(0, offer);
      }
      for (final key in origins.keys) {
        _dropOrigins.remove(key);
      }
      rethrow;
    }
    for (final job in jobs) {
      if (_activeTask(job)) _launch(job);
    }
    return {'batch': plan.batch, 'count': jobs.length, 'skipped': skipped};
  }

  Future<void> _moveChecked(Json data) => _duringTransfer(() async {
    final String source = data['path'], target = data['target'];
    if (_usesTarget(id, source) || _usesTarget(id, target)) {
      throw const FormatException('文件正在传输，请稍后重试');
    }
    await share.moveChecked(source, target, data['item'], data['replace']);
    _clearLocation(source);
    _clearLocation(target);
    await persist();
  });

  void _clearLocation(String path) {
    _invalidateSaved(path);
    final lower = platform == 'Windows' ? path.toLowerCase() : path;
    bool affected(String value) {
      final current = platform == 'Windows' ? value.toLowerCase() : value;
      return current == lower || current.startsWith('$lower/');
    }

    if (_clip != null && affected(_clip!['path'])) _clip = null;
    recent.removeWhere((f) => f['device'] == id && affected(f['path']));
    _links.removeWhere((_, v) => v.$1 == id && affected(v.$2));
  }
}
