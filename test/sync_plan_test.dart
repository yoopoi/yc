import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/engine/storage.dart';
import 'package:sync_everything/engine/sync_plan.dart';
import 'package:sync_everything/engine/sync_store.dart';

const _file = 'note.md';
final _a = 'a' * 64, _b = 'b' * 64, _c = 'c' * 64;
const _dir = 'dir';

Map<String, Json> _tree(Map<String, String> files, int time) => {
  for (final e in files.entries)
    e.key: {
      'path': e.key,
      'dir': e.value == _dir,
      'hash': e.value == _dir ? '' : e.value,
      'size': e.value == _dir ? 0 : 123,
      'time': time,
    },
};

FolderPlan _plan(
  Map<String, String> local,
  Map<String, String> remote, {
  Map<String, Versions> base = const {},
  String mode = 'both',
  bool deletes = false,
  Json choices = const {},
}) => FolderPlan(
  local: _tree(local, 2000),
  remote: _tree(remote, 1000),
  known: base,
  mode: mode,
  deletes: deletes,
  choices: choices,
);

Json _choose(FolderPlan plan, String path, String choice) => {
  path: {'token': plan.conflicts[path]!['token'], 'choice': choice},
};

void main() {
  test(
    'both directions merge disjoint nested trees and acknowledge equal bytes despite clock skew',
    () {
      final initial = _plan(
        {'docs/paper': _a, 'docs': _dir, 'docs/empty': _dir, 'both': _c},
        {'photos/image': _b, 'photos': _dir, 'both': _c},
      );
      expect(initial.conflicts, isEmpty);
      expect(initial.acknowledged, {'both': (_c, _c)});
      expect(
        [
          for (final step in initial.steps)
            (step.path, step.toLocal, step.action),
        ],
        [
          ('docs', false, 'mkdir'),
          ('docs/empty', false, 'mkdir'),
          ('docs/paper', false, 'write'),
          ('photos', true, 'mkdir'),
          ('photos/image', true, 'write'),
        ],
      );
      final base = {
        ...initial.acknowledged,
        for (final step in initial.steps) step.path: step.result,
      };
      final combined = {for (final e in base.entries) e.key: e.value.$1!};
      final next = _plan(
        {...combined, 'docs/paper': _c},
        {...combined, 'photos/image': _a},
        base: base,
      );
      expect(next.acknowledged, isEmpty);
      expect(
        [
          for (final step in next.steps)
            (step.path, step.toLocal, step.expected!['hash'], step.result),
        ],
        [
          ('docs/paper', false, _a, (_c, _c)),
          ('photos/image', true, _b, (_a, _a)),
        ],
      );
    },
  );

  for (final mode in ['push', 'pull']) {
    test(
      '$mode respects the selected direction and protects independent destination changes',
      () {
        final pull = mode == 'pull';
        FolderPlan plan(
          String? source,
          String? target, {
          Map<String, Versions> base = const {},
          Json choices = const {},
        }) {
          final a = {_file: ?source}, b = {_file: ?target};
          return _plan(
            pull ? b : a,
            pull ? a : b,
            base: base,
            mode: mode,
            deletes: true,
            choices: choices,
          );
        }

        final own = plan(null, _b);
        expect(own.steps, isEmpty);
        expect(own.acknowledged[_file], pull ? (_b, null) : (null, _b));
        expect(plan(_c, _b, base: own.acknowledged).conflicts.keys, [_file]);
        expect(plan(_a, null).steps.single.toLocal, pull);
        final base = {_file: (_a, _a)};
        expect(plan(_b, _a, base: base).steps.single.toLocal, pull);
        expect(plan(null, _a, base: base).steps.single.action, 'trash');
        final changed = plan(_a, _c, base: base);
        expect(changed.steps, isEmpty);
        expect(changed.conflicts.keys, [_file]);
        final wrong = _choose(changed, _file, pull ? 'local' : 'remote');
        expect(plan(_a, _c, base: base, choices: wrong).steps, isEmpty);
        final both = _choose(changed, _file, 'both');
        final copy = plan(_a, _c, base: base, choices: both).steps.single;
        expect(copy.toLocal, pull);
        expect(copy.backup, endsWith('.md'));
        expect(copy.source!['hash'], _a);
      },
    );
  }

  test(
    'first contact and divergent edits require a choice tied to the exact pair of versions',
    () {
      final left = {_file: _b}, right = {_file: _c}, base = {_file: (_a, _a)};
      final first = _plan(left, right), edited = _plan(left, right, base: base);
      for (final plan in [first, edited]) {
        expect(plan.steps, isEmpty);
        expect(plan.acknowledged, isEmpty);
        expect(plan.conflicts[_file]!['canKeepBoth'], true);
      }
      final local = _choose(edited, _file, 'local');
      expect(
        _plan(left, right, base: base, choices: local).steps.single.result,
        (_b, _b),
      );
      final remote = _choose(edited, _file, 'remote');
      expect(
        _plan(left, right, base: base, choices: remote).steps.single.toLocal,
        true,
      );
      final stale = _plan(left, {_file: 'd' * 64}, base: base, choices: local);
      expect(stale.steps, isEmpty);
      expect(stale.conflicts.keys, [_file]);
      final ignored = _plan(
        left,
        right,
        base: base,
        choices: _choose(edited, _file, 'ignore'),
      );
      expect(ignored.acknowledged[_file], (_b, _c));
      expect(_plan(left, right, base: ignored.acknowledged).conflicts, isEmpty);
      expect(
        _plan(left, {_file: _a}, base: ignored.acknowledged).conflicts.keys,
        [_file],
      );
      expect(_plan(left, left, base: base).acknowledged[_file], (_b, _b));
      expect(_plan({}, {}, base: base).acknowledged[_file], (null, null));
    },
  );

  test(
    'keep both uses a stable sibling name and skips unrelated preexisting copies',
    () {
      const path = 'work/draft.tex';
      final left = {'work': _dir, path: _b}, right = {'work': _dir, path: _c};
      final choose = _choose(_plan(left, right), path, 'both');
      String copy(Map<String, String> dest) => _plan(
        left,
        dest,
        choices: choose,
      ).steps.firstWhere((s) => s.path == path).backup!;
      final name = copy(right);
      expect(name, startsWith('work/draft ('));
      expect(name, endsWith('.tex'));
      expect(copy({...right, name: _c}), name);
      expect(copy({...right, name: _a}), isNot(name));
    },
  );

  test(
    'deletes are opt-in and edit versus delete is a conflict in either direction',
    () {
      final base = {_file: (_a, _a)};
      final kept = _plan({}, {_file: _a}, base: base);
      expect(kept.steps, isEmpty);
      expect(kept.acknowledged[_file], (null, _a));
      expect(_plan({}, {_file: _a}, base: kept.acknowledged).steps, isEmpty);
      for (final localDelete in [true, false]) {
        final left = {if (!localDelete) _file: _b},
            right = {if (localDelete) _file: _b};
        final conflict = _plan(left, right, base: base, deletes: true);
        expect(conflict.steps, isEmpty);
        expect(conflict.conflicts[_file]!['canKeepBoth'], false);
        for (final takeLocal in [true, false]) {
          final chosen = _choose(
            conflict,
            _file,
            takeLocal ? 'local' : 'remote',
          );
          final step = _plan(
            left,
            right,
            base: base,
            deletes: true,
            choices: chosen,
          ).steps.single;
          expect(step.action, takeLocal == localDelete ? 'trash' : 'write');
          expect(step.toLocal, !takeLocal);
        }
      }
    },
  );

  test(
    'deletion drains managed subtrees children first, but an edited or added child blocks its entire parent',
    () {
      final tree = {'d': _dir, 'd/sub': _dir, 'd/sub/file': _a};
      final base = {for (final e in tree.entries) e.key: (e.value, e.value)};
      final clean = _plan({}, tree, base: base, deletes: true);
      expect(clean.steps.map((s) => s.path), ['d/sub/file', 'd/sub', 'd']);
      expect(clean.steps.every((s) => s.action == 'trash' && !s.toLocal), true);
      for (final changed in [
        {...tree, 'd/sub/file': _b},
        {...tree, 'd/new': _b},
      ]) {
        final unsafe = _plan({}, changed, base: base, deletes: true);
        expect(unsafe.steps, isEmpty);
        expect(unsafe.conflicts['d']!['manual'], true);
      }
    },
  );

  test(
    'a previously unmanaged or divergent child prevents automatic removal of its parent',
    () {
      final dest = {'d': _dir, 'd/private': _b};
      for (final src in [null, _a]) {
        final plan = _plan(
          {},
          dest,
          mode: 'push',
          deletes: true,
          base: {'d': (_dir, _dir), 'd/private': (src, _b)},
        );
        expect(plan.steps, isEmpty);
        expect(plan.conflicts['d']!['manual'], true);
      }
    },
  );

  test(
    'incompatible types and case collisions block descendants without stalling unrelated files',
    () {
      final left = {'work': _dir, 'work/file': _a, 'ok': _b};
      for (final right in [
        {'work': _c},
        {'WORK': _dir, 'WORK/file': _a},
      ]) {
        final plan = _plan(left, right, deletes: true);
        expect(plan.steps.single.path, 'ok');
        expect(plan.conflicts['work']!['manual'], true);
      }
    },
  );
}
