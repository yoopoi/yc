import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'storage.dart';
import 'sync_store.dart';

String? syncVersion(Json? item) => item == null
    ? null
    : item['dir'] == true
    ? 'dir'
    : item['hash'] as String;

class SyncStep {
  SyncStep(this.path, this.toLocal, this.source, this.expected, {this.backup});
  final String path;
  final bool toLocal;
  final Json? source, expected;
  final String? backup;
  String get action => source == null
      ? 'trash'
      : source!['dir'] == true
      ? 'mkdir'
      : 'write';
  Versions get result => (syncVersion(source), syncVersion(source));
}

/// A three-way comparison against the last acknowledged *pair* of versions.
/// No wall-clock ordering is assumed between devices.
class FolderPlan {
  FolderPlan({
    required this.local,
    required this.remote,
    required this.known,
    required this.mode,
    required this.deletes,
    required this.choices,
  }) {
    final paths = {...local.keys, ...remote.keys, ...known.keys};
    final names = <String, String>{};
    final collisions = <String>{};
    final changedParents = <String>{};
    for (final path in paths) {
      if (local.containsKey(path) || remote.containsKey(path)) {
        final key = path.toLowerCase();
        if (names.putIfAbsent(key, () => path) != path) collisions.add(key);
      }
      final old = known[path];
      final l = syncVersion(local[path]), r = syncVersion(remote[path]);
      // A surviving edited child must prevent an automatic subtree delete.
      if (l != null && l != old?.$1 ||
          r != null && r != old?.$2 ||
          (l != null || r != null) && old?.$1 != old?.$2) {
        var slash = path.lastIndexOf('/');
        while (slash != -1) {
          if (!changedParents.add(path.substring(0, slash))) break;
          slash = path.lastIndexOf('/', slash - 1);
        }
      }
    }
    final blocked = <String>{};
    for (final path in paths.toList()..sort()) {
      final parent = p.posix.dirname(path);
      if (blocked.contains(parent)) {
        blocked.add(path);
        continue;
      }
      final left = local[path], right = remote[path];
      final l = syncVersion(left), r = syncVersion(right);
      final current = (l, r);
      final base = known[path];
      final dir = l == 'dir' || r == 'dir';
      late final token = sha256
          .convert(utf8.encode(jsonEncode([path, l, r])))
          .toString();
      void conflict(String reason, {bool manual = false}) {
        if (manual) blocked.add(path);
        conflicts[path] = {
          'path': path,
          'local': left,
          'remote': right,
          'reason': reason,
          'token': token,
          'canKeepBoth': !manual && !dir && left != null && right != null,
          'manual': manual,
        };
      }

      void accept() {
        if (base != current) acknowledged[path] = current;
      }

      void transfer(bool toLocal, {String? backup}) {
        final src = toLocal ? right : left;
        final dst = toLocal ? left : right;
        if (src == null && dir && changedParents.contains(path)) {
          conflict('一端移除了文件夹，另一端还有新增或修改的内容。请先整理目录。', manual: true);
          return;
        }
        final source = toLocal ? remote : local;
        final dest = toLocal ? local : remote;
        if (src != null) {
          // When deletion propagation is off, the destination may have
          // removed a parent. Only recreate it for an actual incoming item.
          var ancestor = parent;
          while (ancestor != '.' && !dest.containsKey(ancestor)) {
            if (_pending.containsKey(ancestor)) break;
            _pending[ancestor] = SyncStep(
              ancestor,
              toLocal,
              source[ancestor]!,
              null,
            );
            ancestor = p.posix.dirname(ancestor);
          }
        }
        _pending[path] = SyncStep(path, toLocal, src, dst, backup: backup);
      }

      if (collisions.contains(path.toLowerCase())) {
        conflict('两端文件名仅大小写不同，请先改成完全相同或不同的名称。', manual: true);
        continue;
      }
      if (l == r) {
        accept();
        continue;
      }
      if (dir && left != null && right != null ||
          l != null &&
              base?.$1 != null &&
              (l == 'dir') != (base!.$1 == 'dir') ||
          r != null &&
              base?.$2 != null &&
              (r == 'dir') != (base!.$2 == 'dir')) {
        conflict('同一路径混用了文件与文件夹，请先改名或整理。', manual: true);
        continue;
      }
      if (base == current) continue;
      final choice = choices[path];
      if (choice is Map && choice['token'] == token) {
        final action = choice['choice'];
        if (action == 'ignore') {
          accept();
          continue;
        }
        if (action == 'both' && !dir && left != null && right != null) {
          final toLocal = mode == 'pull';
          final loser = toLocal ? left : right;
          final backup = _backup(path, token, loser, names);
          if (backup == null) {
            conflict('文件名过长或副本名已占用，请先改名。', manual: true);
          } else {
            transfer(toLocal, backup: backup);
          }
          continue;
        }
        if (action == 'local' && mode != 'pull' ||
            action == 'remote' && mode != 'push') {
          transfer(action == 'remote');
          continue;
        }
      }

      if (base == null) {
        if (l != null && r != null) {
          conflict('首次同步时两端已有同名文件，内容不同。');
        } else if (mode == 'push' && l == null || mode == 'pull' && r == null) {
          accept(); // A destination-only item was never managed by the source.
        } else {
          transfer(l == null);
        }
        continue;
      }
      final lc = l != base.$1, rc = r != base.$2;
      if (lc && rc) {
        conflict(
          dir
              ? '目录的删除与新建发生冲突，请先整理。'
              : l == null || r == null
              ? '一端已删除，另一端修改了内容。'
              : '两端都修改了这个文件。',
          manual: dir,
        );
        continue;
      }
      final toLocal = mode == 'both' ? rc : mode == 'pull';
      final src = toLocal ? r : l;
      final dst = toLocal ? l : r;
      final oldSrc = toLocal ? base.$2 : base.$1;
      final oldDst = toLocal ? base.$1 : base.$2;
      if (src == null) {
        if (!deletes || oldSrc == null) {
          accept();
        } else if (oldSrc != oldDst) {
          conflict('已删除的来源和目标上次保留了不同内容。', manual: dir);
        } else {
          transfer(toLocal);
        }
      } else if (dst != null && (oldSrc != oldDst || (toLocal ? lc : rc))) {
        conflict('目标已有独立修改，覆盖前请确认要保留的版本。', manual: dir);
      } else {
        transfer(toLocal);
      }
    }
    // Parent folders first for additions, children first for removals.
    steps = _pending.values.toList()
      ..sort((a, b) {
        final del = a.source == null;
        if (del != (b.source == null)) return del ? 1 : -1;
        return del ? b.path.compareTo(a.path) : a.path.compareTo(b.path);
      });
  }

  final Map<String, Json> local, remote;
  final Map<String, Versions> known;
  final String mode;
  final bool deletes;
  final Json choices;
  final conflicts = <String, Json>{};
  final acknowledged = <String, Versions>{};
  final _pending = <String, SyncStep>{};
  late final List<SyncStep> steps;

  String? _backup(
    String path,
    String token,
    Json loser,
    Map<String, String> names,
  ) {
    final ext = p.posix.extension(path);
    final stem = p.posix.withoutExtension(path);
    for (int i = 0; i < 32; i++) {
      final suffix = i == 0 ? '' : '-$i';
      final name = '$stem (冲突副本 ${token.substring(0, 8)}$suffix)$ext';
      if (p.posix.basename(name).length > 245) return null;
      final canonical = name.toLowerCase();
      if (!names.containsKey(canonical) ||
          names[canonical] == name &&
              [local[name], remote[name]].every(
                (f) => f == null || syncVersion(f) == syncVersion(loser),
              )) {
        names[canonical] = name;
        return name;
      }
    }
    return null;
  }
}
