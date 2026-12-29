part of 'desk.dart';

// A Windows shell drop requests real files. Only the native process can mint
// and claim a private staging directory. No renderer-selected output paths or
// native paths are accepted in the RPC, persisted, or returned in snapshots.
extension _ShellExport on Desk {
  Json get _exportProgress {
    final item = _exports.values.first;
    return {
      'count': item['count'],
      'done': item['done'],
      'total': item['total'],
      'name': item['name'],
      'waiting': item['waiting'] == true,
    };
  }

  Future<Json> _exportFiles(Json args) async {
    final token = args['token'];
    final raw = args['items'];
    if (platform != 'Windows' ||
        token is! String ||
        !_dropToken.hasMatch(token) ||
        raw is! List ||
        raw.isEmpty ||
        raw.length > 512 ||
        raw.first is! Map ||
        !validId(raw.first['device'])) {
      throw const FormatException('无效的拖出请求，请重新选择文件');
    }
    if (_exports.containsKey(token) || _exports.length >= 3) {
      throw const FormatException('正在准备拖出文件，请稍后再试');
    }
    final String from = raw.first['device'];
    _canDrop(from);
    final scope = _scope(from);
    final key = randomKey();
    final job = <String, dynamic>{
      'key': key,
      'from': from,
      'to': id,
      'fromShare': ?scope,
      'count': raw.length,
      'done': 0,
      'total': 0,
    };
    _exports[token] = job;
    void guard() {
      if (_stopping || job['cancelled'] == true) {
        throw const FormatException('已取消拖出');
      }
    }

    final names = <String>[];
    // A shell drop has a live receiver waiting. Reuse verified offsets on
    // a transient route change, without leaving an unbounded background job.
    Future<T> retry<T>(Future<T> Function() action) async {
      int? until;
      while (true) {
        guard();
        try {
          final value = await action();
          job.remove('waiting');
          return value;
        } catch (e) {
          if (from == id || !_temporary(e)) rethrow;
          until ??= now + 25000;
          if (now >= until) rethrow;
          job['waiting'] = true;
          if (active && server != null) unawaited(check(from));
          await Future<void>.delayed(const Duration(milliseconds: 800));
        }
      }
    }

    try {
      await _duringTransfer(() async {
        final root = await native('claimExport', {'token': token});
        if (root is! String ||
            !p.isAbsolute(root) ||
            await FileSystemEntity.type(root, followLinks: false) !=
                FileSystemEntityType.directory) {
          throw const FormatException('拖出请求已过期，请重试');
        }
        final absolute = await Directory(root).resolveSymbolicLinks();
        final shared = await share.root.resolveSymbolicLinks();
        if (p.equals(absolute, shared) ||
            p.isWithin(shared, absolute) ||
            p.isWithin(absolute, shared) ||
            !await Directory(absolute).list().isEmpty) {
          throw const FormatException('临时目录与共享目录冲突');
        }
        _checkDropBoundary(absolute);
        final output = Share(Directory(absolute));
        final seen = <String>{};
        final todo = <(Json, String)>[];
        Future<void> collect(Json item, String dir, int depth) async {
          guard();
          if (depth > 60 || todo.length >= 20000) {
            throw const FormatException('目录层级或文件数量超出限制');
          }
          final relative = joinPath(dir, item['name']);
          if (!seen.add(relative.toLowerCase())) {
            throw const FormatException('存在 Windows 无法区分的同名文件，请先重命名');
          }
          todo.add((item, relative));
          if (item['dir'] != true) {
            job['total'] += item['size'];
            return;
          }
          final children = await retry(
            () => entries(from, item['path'], strict: true, scope: scope),
          );
          for (final child in children) {
            if (child['path'] != joinPath(item['path'], child['name'])) {
              throw const FormatException('设备返回了无效路径');
            }
            await collect(child, relative, depth + 1);
          }
        }

        for (final value in raw) {
          if (value is! Map ||
              value['device'] != from ||
              value['path'] is! String ||
              value['time'] is! int ||
              value['dir'] is! bool) {
            throw const FormatException('请选择同一设备上的文件和文件夹');
          }
          _checkScope(value['shareId'], from);
          final item = normalize(Json.from(value));
          names.add(item['name']);
          await collect(item, '', 0);
        }
        var base = 0;
        try {
          for (final (item, path) in todo) {
            guard();
            job['name'] = item['name'];
            if (item['dir'] == true) {
              await output.resumeDirectory(path, from, key);
            } else {
              // Reuse the same authenticated ranged read and content checks
              // as normal downloads without publishing files into our share.
              job.remove('digest');
              await retry(
                () => _copyFile(job, item, path, base, guard, output: output),
              );
              guard();
              base += item['size'] as int;
              _speed(job, base);
              final time = item['time'] as int;
              if (time > 0) {
                await File(
                  await output.resolve(path),
                ).setLastModified(DateTime.fromMillisecondsSinceEpoch(time));
              }
            }
          }
        } finally {
          await output.cancelResume(from, key);
        }
        guard();
      });
      return {'names': names};
    } finally {
      _samples.remove(key);
      _exports.remove(token);
    }
  }
}
