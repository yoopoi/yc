import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

final _mine = 'a' * 64, _peer = 'b' * 64;

class _SyncApp {
  String remoteRoot = 'remote-share';
  bool writable = true, online = true;
  final jobs = <J>[];
  final requests = <(String, J)>[];
  J? created, decision;
  bool overlapping = false, eInk = false;

  J job([String mode = 'both']) => {
    'id': 'job',
    'peer': _peer,
    'peerName': 'Cloud',
    'mode': mode,
    'localPath': 'Projects',
    'remotePath': 'Backup',
    'deletes': false,
    'status': 'idle',
    'paused': false,
    'lastSync': 1717171717000,
    'copied': 5,
    'deleted': 0,
  };

  Future<J> call(String op, J args) async {
    if (op != 'state') requests.add((op, args));
    switch (op) {
      case 'state':
        return {
          'shareId': 'local-share',
          'eink': eInk,
          'devices': [
            {
              'id': _mine,
              'self': true,
              'platform': 'Windows',
              'name': '我的电脑',
              'online': true,
              'paired': true,
            },
            {
              'id': _peer,
              'self': false,
              'platform': 'Android',
              'name': 'Cloud',
              'online': online,
              'paired': true,
              'stats': {
                'shareId': remoteRoot,
                'folderSync': true,
                'writable': writable,
              },
            },
          ],
          'syncJobs': [
            for (final job in jobs) {...job},
          ],
        };
      case 'list':
        final mine = args['device'] == _mine;
        final folder = mine ? 'Projects' : 'Backup';
        final path = args['path'];
        return {
          'entries': [
            if (path == '')
              {
                'path': folder,
                'name': folder,
                'dir': true,
                'time': 0,
                'size': 0,
              },
            if (path == 'Projects')
              {
                'path': 'Projects/notes',
                'name': 'notes',
                'dir': true,
                'time': 0,
                'size': 0,
              },
            {
              'path': 'doc.txt',
              'name': 'doc.txt',
              'dir': false,
              'time': 1,
              'size': 32,
            },
          ],
        };
      case 'syncCreate':
        if (overlapping) throw const FormatException('文件夹与已有任务重叠');
        created = args;
        jobs.add({...job(), ...args});
        return {'id': 'job'};
      case 'syncPause':
        jobs.first['paused'] = args['paused'];
      case 'syncRemove':
        jobs.clear();
      case 'syncResolve':
        decision = args;
        jobs.first.remove('conflicts');
    }
    return {};
  }
}

Finder _action(String hint) =>
    find.byWidgetPredicate((w) => w is Hit && w.hint == hint);

Future<void> _tap(WidgetTester t, Object target) async {
  final f = (target is String ? find.text(target) : target as Finder).last;
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

Future<void> _open(
  WidgetTester t,
  _SyncApp app, {
  double width = 1120,
  bool menu = true,
}) async {
  t.view.physicalSize = Size(width, 760);
  t.view.devicePixelRatio = 1;
  addTearDown(() {
    t.view.reset();
    display.value = (power: false, eink: false);
  });
  await t.pumpWidget(SyncDesk(call: app.call, home: Workspace(call: app.call)));
  await t.pumpAndSettle();
  if (!menu) return;
  if (width >= 760) {
    await _tap(t, '文件夹同步');
  } else {
    await _tap(t, '传输记录');
    await _tap(t, _action('文件夹同步'));
  }
}

const _entry = {
  'dir': false,
  'size': 100,
  'time': 1717150000000,
  'hash': 'abababab',
};
J _conflict(String path) => {
  'path': path,
  'local': _entry,
  'remote': {..._entry, 'size': 24, 'hash': 'cdcdcdcd'},
  'token': 'token-$path',
  'canKeepBoth': true,
  'reason': '两端都修改了文件',
};

void main() {
  for (final width in [320.0, 1160.0]) {
    testWidgets('pick nested folders and control a sync job at $width', (
      t,
    ) async {
      final app = _SyncApp();
      await _open(t, app, width: width);
      await _tap(t, '新建同步');
      await _tap(t, '本机文件夹');
      expect(find.text('doc.txt'), findsNothing);
      await _tap(t, 'Projects');
      await _tap(t, 'notes');
      await _tap(t, _action('上级目录'));
      await _tap(t, '选择当前目录');
      await _tap(t, '对方文件夹');
      await _tap(t, 'Backup');
      await _tap(t, '选择当前目录');
      await _tap(t, '同步删除');
      await _tap(t, '开始同步');
      expect(app.created, {
        'peer': _peer,
        'mode': 'both',
        'deletes': true,
        'localPath': 'Projects',
        'remotePath': 'Backup',
        'shareId': 'local-share',
        'peerShare': 'remote-share',
      });
      expect(find.text('已同步'), findsOneWidget);
      expect(find.text('已复制 5 个文件'), findsOneWidget);
      await _tap(t, '暂停同步');
      expect(find.text('已暂停'), findsOneWidget);
      await _tap(t, '继续同步');
      await _tap(t, '立即同步');
      expect(app.requests.last.$1, 'syncNow');
      expect(app.requests.last.$2, {'id': 'job'});
      await _tap(t, _action('解除同步'));
      await _tap(t, '确认');
      expect(app.jobs, isEmpty);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
  testWidgets(
    'read-only peers support pull, root changes block stale selection',
    (t) async {
      final app = _SyncApp()..writable = false;
      await _open(t, app);
      await _tap(t, '新建同步');
      expect(find.textContaining('对方只允许读取'), findsOneWidget);
      for (final side in ['本机文件夹', '对方文件夹']) {
        await _tap(t, side);
        await _tap(t, '选择当前目录');
      }
      await _tap(t, '仅发送');
      await _tap(t, '开始同步');
      expect(app.created, isNull);
      await _tap(t, '仅接收');
      expect(find.textContaining('对方只允许读取'), findsNothing);
      app.remoteRoot = 'changed';
      await t.pump(const Duration(seconds: 2));
      await t.pump(const Duration(seconds: 1));
      await t.pumpAndSettle();
      await _tap(t, '开始同步');
      expect(app.created, isNull);
      expect(find.textContaining('共享目录已更换'), findsOneWidget);
      await _tap(t, '对方文件夹');
      await _tap(t, '选择当前目录');
      app.overlapping = true;
      await _tap(t, '开始同步');
      expect(find.textContaining('文件夹与已有任务重叠'), findsOneWidget);
      app.overlapping = false;
      await _tap(t, '开始同步');
      expect(app.created?['mode'], 'pull');
      expect(app.created?['peerShare'], 'changed');
      expect(app.created?['deletes'], isFalse);
      expect(app.created?['localPath'], '');
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('split pane shortcut binds both displayed directories', (
    t,
  ) async {
    final app = _SyncApp();
    await _open(t, app, menu: false);
    await _tap(t, '文件管理');
    await _tap(t, 'Projects');
    await _tap(t, _action('双窗格  Ctrl + Shift + E'));
    await _tap(t, 'Backup');
    await _tap(t, _action('文件夹操作'));
    await _tap(t, '同步此文件夹');
    await _tap(t, '仅发送');
    await _tap(t, '开始同步');
    expect(app.created?['localPath'], 'Projects');
    expect(app.created?['remotePath'], 'Backup');
    expect(app.created?['mode'], 'push');
    expect(find.text('已同步'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('show resumed byte progress and verification on a phone', (
    t,
  ) async {
    final app = _SyncApp();
    app.jobs.add({
      ...app.job(),
      'status': 'syncing',
      'total': 3,
      'done': 1,
      'currentPath': 'Projects/media/test.mp4',
      'fileSize': 32 << 20,
      'fileBytes': 8 << 20,
      'resumedAt': 4 << 20,
    });
    await _open(t, app, width: 360);
    expect(find.text('Projects/media/test.mp4'), findsOneWidget);
    expect(find.text('8.0 MB / 32.0 MB'), findsOneWidget);
    expect(find.text('从 4.0 MB 续传'), findsOneWidget);
    expect(find.text('1 / 3 项'), findsOneWidget);
    app.jobs.first['fileBytes'] = 32 << 20;
    await t.pump(const Duration(seconds: 2));
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(find.text('正在校验'), findsOneWidget);
    expect(find.textContaining('续传'), findsNothing);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('resolve one of several conflicts and send its version token', (
    t,
  ) async {
    final app = _SyncApp()..eInk = true;
    app.jobs.add({
      ...app.job(),
      'status': 'conflict',
      'conflicts': [_conflict('one.txt'), _conflict('two.txt')],
    });
    await _open(t, app, width: 360);
    await _tap(t, '2 个冲突待处理');
    await _tap(t, 'two.txt');
    expect(find.text('保留两份'), findsOneWidget);
    expect(find.text('采用本机版本'), findsOneWidget);
    expect(find.text('采用对方版本'), findsOneWidget);
    await _tap(t, '应用选择');
    expect(app.decision, {
      'id': 'job',
      'path': 'two.txt',
      'token': 'token-two.txt',
      'choice': 'both',
    });
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'one-way cannot overwrite the source; manual cases stay blocked',
    (t) async {
      final app = _SyncApp();
      app.jobs.add({
        ...app.job('pull'),
        'status': 'conflict',
        'conflicts': [
          {..._conflict('one.txt'), 'remote': null, 'canKeepBoth': false},
          {..._conflict('two.txt'), 'manual': true},
        ],
      });
      await _open(t, app);
      await _tap(t, '2 个冲突待处理');
      await _tap(t, 'two.txt');
      expect(find.textContaining('请先在文件管理'), findsOneWidget);
      await _tap(t, '知道了');
      expect(app.decision, isNull);
      await _tap(t, '2 个冲突待处理');
      await _tap(t, 'one.txt');
      expect(find.text('保留两份'), findsNothing);
      expect(find.text('采用本机版本'), findsNothing);
      expect(find.text('采用对方的删除操作'), findsOneWidget);
      await _tap(t, '应用选择');
      expect(app.decision, isNull);
      await _tap(t, '各自保留');
      await _tap(t, '应用选择');
      expect(app.decision?['choice'], 'ignore');
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
