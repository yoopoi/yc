import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

final _pc = 'a' * 64;

class _Api {
  final answers = <J>[];
  bool protected = false;
  J item(String name, {bool dir = false}) => {
    'dir': dir,
    'name': name,
    'path': name,
    'size': 1000,
    'time': 123,
  };
  Future<J> call(String op, J a) async {
    switch (op) {
      case 'state':
        return {
          'devices': [
            {
              'id': _pc,
              'self': true,
              'platform': 'Windows',
              'paired': true,
              'online': true,
              'name': 'PC',
            },
          ],
        };
      case 'list':
        return {
          'entries': [item('目标', dir: true), item('a.txt'), item('b.txt')],
        };
      case 'dropTransfer':
        expect(a['ask'], true);
        expect(a['items'], hasLength(2));
        return {
          'pending': 't1',
          'conflicts': [
            for (final i in [0, 1])
              {
                'index': i,
                ...item(i == 0 ? 'a.txt' : 'b.txt'),
                'existing': item(i == 0 ? 'a.txt' : 'b.txt', dir: i == 1),
                'canReplace': i == 0 || !protected,
                'suggestion': i == 0 ? 'a (2).txt' : 'b (2).txt',
              },
          ],
        };
      case 'resolveDrop':
        answers.add(a);
        return {'count': 1, 'skipped': 1};
      default:
        return {};
    }
  }
}

Future<void> tap(WidgetTester t, Finder f) async {
  await t.ensureVisible(f.first);
  await t.pumpAndSettle();
  await t.tap(f.first);
  await t.pumpAndSettle();
}

Finder hint(String title) =>
    find.byWidgetPredicate((w) => w is Hit && w.hint == title);
Future<_Api> _start(WidgetTester t, {bool protected = false}) async {
  t.view.physicalSize = const Size(1000, 610);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final api = _Api()..protected = protected;
  await t.pumpWidget(SyncDesk(call: api.call, home: Workspace(call: api.call)));
  await t.pumpAndSettle();
  await tap(t, find.text('文件管理'));
  await tap(t, hint('选择 a.txt'));
  await tap(t, hint('选择 b.txt'));
  final gesture = await t.startGesture(
    t.getCenter(find.text('a.txt')),
    kind: PointerDeviceKind.mouse,
  );
  await gesture.moveBy(const Offset(35, 0));
  await t.pump();
  await gesture.moveTo(t.getCenter(find.text('目标')));
  await t.pump();
  await gesture.up();
  await gesture.removePointer();
  await t.pumpAndSettle();
  expect(find.text('目标位置存在同名项'), findsOneWidget);
  expect(find.textContaining('a (2).txt'), findsOneWidget);
  return api;
}

void main() {
  testWidgets('mobile receive asks before replacing an existing local file', (
    t,
  ) async {
    t.view.physicalSize = const Size(320, 590);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final api = _Api(), phone = 'b' * 64;
    final file = api.item('report.md');
    final answers = <J>[];
    Future<J> call(String op, J args) async {
      if (op == 'state') {
        return {
          'devices': [
            for (final id in [_pc, phone])
              {
                'id': id,
                'self': id == _pc,
                'name': id == _pc ? '手机' : '电脑',
                'online': true,
                'paired': true,
                'platform': id == _pc ? 'Android' : 'Windows',
              },
          ],
          'offers': [
            {
              ...file,
              'offer': 'receipt1',
              'from': phone,
              'at': DateTime.now().millisecondsSinceEpoch,
            },
          ],
        };
      }
      if (op == 'answer') {
        expect(args['ask'], isTrue);
        return {
          'pending': 'receive1',
          'conflicts': [
            {
              ...file,
              'index': 0,
              'existing': file,
              'canReplace': true,
              'suggestion': 'report (2).md',
            },
          ],
        };
      }
      if (op == 'resolveDrop') {
        answers.add(args);
        return {'count': 1};
      }
      return {};
    }

    await t.pumpWidget(SyncDesk(call: call, home: Workspace(call: call)));
    await t.pumpAndSettle();
    await tap(t, find.text('传输记录'));
    await tap(t, find.text('接收'));
    expect(find.text('手机 / 共享目录'), findsOneWidget);
    await tap(t, find.text('替换目标'));
    expect(answers, isEmpty);
    await tap(t, find.text('确认替换'));
    expect(answers.single['choices'], {'0': 'replace'});
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('per item choices stay pending until the final confirmation', (
    t,
  ) async {
    final api = await _start(t);
    await tap(t, find.text('跳过'));
    await tap(t, find.text('下一项'));
    expect(api.answers, isEmpty);
    expect(find.textContaining('整体替换文件夹'), findsOneWidget);
    await tap(t, find.text('替换目标'));
    await tap(t, find.text('确认替换'));
    expect(api.answers.single, {
      'pending': 't1',
      'choices': {'0': 'skip', '1': 'replace'},
    });
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('keep both by default and apply to remaining conflicts', (
    t,
  ) async {
    final api = await _start(t);
    await tap(t, hint('应用到剩余冲突'));
    await tap(t, find.text('确认'));
    expect(api.answers.single['choices'], {'0': 'keep', '1': 'keep'});
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets(
    'cannot apply replace across a protected item, cancel releases ticket',
    (t) async {
      final api = await _start(t, protected: true);
      await tap(t, find.text('替换目标'));
      expect(find.textContaining('部分项目无法替换'), findsOneWidget);
      await tap(t, find.text('下一项'));
      expect(t.widget<Hit>(hint('替换目标').first).action, isNull);
      await tap(t, find.text('取消'));
      expect(api.answers.single, {'pending': 't1', 'cancel': true});
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
