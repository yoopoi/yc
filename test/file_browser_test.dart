import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

void main() {
  for (final width in [320.0, 360.0, 760.0, 1180.0]) {
    testWidgets(
      'browse, select, search, and inspect transfer progress at $width',
      (t) async {
        t.view.physicalSize = Size(width, 780);
        t.view.devicePixelRatio = 1;
        addTearDown(() {
          t.view.reset();
          display.value = (eink: false, power: false);
          appearance.value = 'system';
        });
        final me = 'ab' * 32;
        final other = 'cd' * 32;
        String? path;
        final now = DateTime.now().millisecondsSinceEpoch;
        final book = <String, dynamic>{
          'name': 'A.txt',
          'path': 'A.txt',
          'dir': false,
          'size': 2048,
          'time': now,
        };
        final calls = <(String, J)>[];
        Future<J> api(String op, J args) async {
          if (op == 'state') {
            return {
              'theme': width == 1180 || width == 320 ? 'dark' : 'light',
              'eink': width == 360,
              'devices': [
                for (final local in [true, false])
                  {
                    'id': local ? me : other,
                    'platform': local ? 'Android' : 'Windows',
                    'self': local,
                    'paired': true,
                    'online': true,
                    'name': local ? '我的本地' : '办公电脑',
                    'host': '192.168.1.2',
                    'stats': <String, dynamic>{'writable': false},
                  },
              ],
              'root': 'Shared',
              'networks': [],
              'recent': [
                {...book, 'at': now, 'device': me, 'source': '我的本地'},
              ],
              'offers': [],
              'tasks': [
                {
                  ...book,
                  'at': now,
                  'key': 'key',
                  'state': 'running',
                  'total': 2048,
                  'done': 1024,
                  'speed': 512,
                  'from': other,
                  'to': me,
                },
              ],
            };
          }
          if (op == 'list') {
            path = args['path'];
            return {
              'entries': [
                if (path == '') ...[
                  book,
                  {
                    ...book,
                    'name': 'Z.md',
                    'path': 'Z.md',
                    'size': 512,
                    'time': now - 5000,
                  },
                  {...book, 'name': '工作', 'path': '工作', 'dir': true, 'size': 0},
                ],
                if (path == '工作')
                  {
                    ...book,
                    'name': '设计图',
                    'path': '工作/设计图',
                    'dir': true,
                    'size': 0,
                  },
              ],
            };
          }
          calls.add((op, args));
          return {};
        }

        await t.pumpWidget(SyncDesk(call: api, home: Workspace(call: api)));
        await t.pumpAndSettle();
        Future<void> tap(Finder f) async {
          await t.ensureVisible(f);
          await t.pumpAndSettle();
          await t.tap(f);
          await t.pumpAndSettle();
        }

        Future<void> label(String name) => tap(find.text(name).last);
        Future<void> hit(String hint) => tap(
          find
              .byWidgetPredicate(
                (widget) => widget is Hit && widget.hint == hint,
              )
              .first,
        );

        await label('文件管理');
        expect(path, '');
        expect(find.text('A.txt'), findsOneWidget);
        expect(
          t.getTopLeft(find.text('工作')).dy,
          lessThan(t.getTopLeft(find.text('A.txt')).dy),
        );
        if (width == 1180) {
          await label('大小');
          expect(
            t.getTopLeft(find.text('Z.md')).dy,
            lessThan(t.getTopLeft(find.text('A.txt')).dy),
          );
          await label('大小');
          expect(
            t.getTopLeft(find.text('A.txt')).dy,
            lessThan(t.getTopLeft(find.text('Z.md')).dy),
          );
          await label('类型');
          expect(
            t.getTopLeft(find.text('Z.md')).dy,
            lessThan(t.getTopLeft(find.text('A.txt')).dy),
          );
          await label('修改日期');
          await hit('选择 A.txt');
        } else {
          await hit('多选');
          await label('A.txt');
        }
        expect(find.text('已选 1 项'), findsOneWidget);
        final search = find.byType(CupertinoTextField).first;
        await t.enterText(search, 'Z.md');
        await t.pumpAndSettle();
        if (width < 760) {
          t.view.viewInsets = const FakeViewPadding(bottom: 425);
          await t.pumpAndSettle();
          expect(t.widget<CupertinoTextField>(search).controller?.text, 'Z.md');
          expect(t.testTextInput.isVisible, isTrue);
          t.view.resetViewInsets();
          await t.pumpAndSettle();
        }
        expect(find.text('1 项已隐藏'), findsOneWidget);
        await hit('全选');
        expect(find.text('已选 2 项'), findsOneWidget);
        await hit('取消选择');
        await hit('清空');
        await label('工作');
        await label('设计图');
        expect(path, '工作/设计图');
        expect(find.text('文件夹为空'), findsOneWidget);
        await hit('转到 工作');
        expect(path, '工作');
        await hit('上级目录');
        expect(path, '');
        await hit('切换视图');
        expect(find.byType(GridView), findsOneWidget);
        await label('最近查看');
        expect(find.text('今天'), findsOneWidget);
        await hit('打开所在文件夹');
        expect(find.text('工作'), findsOneWidget);
        await label('我的设备');
        await label('办公电脑');
        await label('浏览文件');
        expect(find.text('只读'), findsOneWidget);
        final remoteFile = t
            .widgetList<FileArt>(find.byType(FileArt))
            .singleWhere((widget) => widget.file['name'] == 'A.txt');
        expect(remoteFile.faded, isTrue);
        expect(remoteFile.progress, .5);
        expect(
          t.widgetList<Hit>(find.byType(Hit)).any((w) => w.hint == '新建文件夹'),
          isFalse,
        );
        await label('传输记录');
        expect(find.textContaining('50%'), findsOneWidget);
        await hit('取消传输');
        expect(
          calls.any((c) => c.$1 == 'cancel' && c.$2['key'] == 'key'),
          isTrue,
        );
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
