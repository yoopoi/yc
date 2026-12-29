import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

class _App {
  _App(this.platform);
  final String platform;
  final self = 'a' * 64, peer = 'b' * 64;
  final calls = <(String, J)>[];
  final favorites = <String>{};
  final rows = <J>[];
  Completer<J>? delayed;
  bool failPage = false;

  J file(String id, int seq) => {
    'kind': 'file',
    'state': 'complete',
    'id': id,
    'peer': self,
    'seq': seq,
    'at': DateTime(2026, 1, 5).millisecondsSinceEpoch + seq,
    'mine': true,
    'name': '$id.txt',
    'size': 42,
  };

  J note(String id, String text) => {
    'kind': 'text',
    'state': 'sent',
    'id': id,
    'peer': peer,
    'seq': 9,
    'at': DateTime.now().millisecondsSinceEpoch,
    'mine': false,
    'text': text,
  };

  Iterable<J> sent(String name) =>
      calls.where((c) => c.$1 == name).map((c) => c.$2);

  Future<J> call(String op, J a) async {
    calls.add((op, a));
    switch (op) {
      case 'state':
        return {
          'devices': [
            {
              'platform': platform,
              'name': 'this',
              'id': self,
              'self': true,
              'online': true,
            },
            {
              'platform': 'Windows',
              'name': '工作电脑',
              'id': peer,
              'paired': true,
              'online': false,
            },
          ],
          'networks': [],
          'chats': [],
        };
      case 'chatList':
        return {
          'messages': a['after'] != null ? [note('next', '后续内容')] : <J>[],
        };
      case 'chatLocate':
        return {
          'messages': [note(a['id'], '原消息内容')],
          'newer': true,
          'older': false,
        };
      case 'chatSearch':
        if (a['query'] == '等一下') return delayed!.future;
        if (a['cursor'] != null) {
          if (failPage) throw const FormatException('暂时无法读取');
          return {
            'messages': [note('older', '早期记录')],
          };
        }
        final category = a['category'];
        if (category == 'all' && a['device'] != self) {
          return {
            'messages': [note('latest', '最新记录')],
            'cursor': 'next-page',
          };
        }
        if (category == 'code') {
          return {
            'messages': [note('found', '${'很早以前' * 64}识别_100%')],
          };
        }
        if (category == 'links') {
          return {
            'messages': [
              {...note('link', '读一下 https://example.org/page。'), 'peer': self},
            ],
          };
        }
        return {
          'messages': [
            for (final row in rows.reversed)
              if (category != 'favorites' || favorites.contains(row['id']))
                {...row, 'favorite': favorites.contains(row['id'])},
          ],
        };
      case 'chatFavorite':
        if (a['value']) {
          favorites.add(a['id']);
        } else {
          favorites.remove(a['id']);
        }
        return {'favorite': a['value']};
      case 'chatDelete':
        rows.removeWhere((row) => (a['ids'] as List).contains(row['id']));
        return {};
      case 'chatForward':
        return {'count': 2, 'failed': 0};
      case 'chatDragOut':
        return {'dropped': true};
      default:
        return {};
    }
  }
}

Future<void> _tap(WidgetTester t, Finder finder) async {
  await t.tap(finder.last);
  await t.pumpAndSettle();
}

Finder _key(String id) => find.byKey(ValueKey(id));

Future<_App> _start(
  WidgetTester t,
  double width, {
  bool library = false,
}) async {
  t.view.physicalSize = Size(width, 780);
  t.view.devicePixelRatio = 1;
  addTearDown(() {
    t.view.reset();
    display.value = (eink: false, power: false);
    appearance.value = 'system';
  });
  final app = _App(width < 720 ? 'Android' : 'Windows');
  app.rows.addAll([app.file('first', 1), app.file('second', 2)]);
  await t.pumpWidget(SyncDesk(call: app.call));
  await t.pumpAndSettle();
  if (library && width < 720) await _tap(t, find.text('我的本地'));
  await _tap(t, _key(library ? 'chat-library-open' : 'chat-global-search'));
  return app;
}

void main() {
  testWidgets(
    'e-ink search keeps input while keyboard opens and handles reverse date selection',
    (t) async {
      final app = await _start(t, 320);
      display.value = (eink: true, power: true);
      await t.pumpAndSettle();
      await t.enterText(_key('library-search'), '时间');
      t.view.viewInsets = const FakeViewPadding(bottom: 405);
      await t.pump(const Duration(milliseconds: 250));
      await t.pumpAndSettle();
      expect(
        t
            .widget<CupertinoTextField>(_key('library-search'))
            .focusNode!
            .hasFocus,
        isTrue,
      );
      expect(app.sent('chatSearch').last['query'], '时间');
      t.view.resetViewInsets();
      await t.pumpAndSettle();
      await _tap(t, _key('library-dates'));
      final now = DateTime.now();
      final month = now.month.toString().padLeft(2, '0');
      await _tap(t, _key('library-date-${now.year}/$month/15'));
      await _tap(t, _key('library-date-${now.year}/$month/03'));
      await _tap(t, find.text('应用日期'));
      final filter = app.sent('chatSearch').last;
      expect(
        filter['from'],
        DateTime(now.year, now.month, 3).millisecondsSinceEpoch,
      );
      expect(
        filter['until'],
        DateTime(now.year, now.month, 16).millisecondsSinceEpoch,
      );
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'global search filters by device, inclusive date and type, locates the original',
    (t) async {
      final app = await _start(t, 350);
      await _tap(t, _key('library-device'));
      await _tap(t, find.text('工作电脑'));
      await _tap(t, _key('library-dates'));
      await _tap(t, find.text('近 7 天'));
      await _tap(t, _key('library-category-code'));
      await t.enterText(_key('library-search'), '识别_100%');
      await t.pump(const Duration(milliseconds: 260));
      await t.pumpAndSettle();
      final request = app.sent('chatSearch').last;
      final now = DateTime.now();
      expect(request['device'], app.peer);
      expect(request['category'], 'code');
      expect(request['query'], '识别_100%');
      expect(
        request['from'],
        DateTime(now.year, now.month, now.day - 6).millisecondsSinceEpoch,
      );
      expect(
        request['until'],
        DateTime(now.year, now.month, now.day + 1).millisecondsSinceEpoch,
      );
      expect(find.textContaining('识别_100%', findRichText: true), findsWidgets);
      await _tap(t, _key('library-result-${app.peer}-found'));
      expect(app.sent('chatLocate').single, {
        'id': 'found',
        'device': app.peer,
      });
      expect(find.text('历史消息'), findsOneWidget);
      await _tap(t, find.text('查看后续'));
      expect(app.sent('chatList').last['after'], 'found');
      await _tap(t, find.text('回到最新'));
      expect(find.text('历史消息'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'search retries pagination and discards delayed results from previous query',
    (t) async {
      final app = await _start(t, 1000);
      app.failPage = true;
      await _tap(t, find.text('加载更多'));
      expect(find.text('暂时无法读取'), findsOneWidget);
      expect(find.text('最新记录'), findsOneWidget);
      app.failPage = false;
      await _tap(t, find.text('重试'));
      expect(app.sent('chatSearch').last['cursor'], 'next-page');
      expect(find.text('早期记录'), findsOneWidget);
      app.delayed = Completer<J>();
      await t.enterText(_key('library-search'), '等一下');
      await t.pump(const Duration(milliseconds: 250));
      expect(app.sent('chatSearch').last['query'], '等一下');
      await t.enterText(_key('library-search'), '新查询');
      app.delayed!.complete({
        'messages': [app.note('stale', '过期结果')],
      });
      await t.pump();
      expect(find.text('过期结果'), findsNothing);
      await t.pump(const Duration(milliseconds: 250));
      await t.pumpAndSettle();
      expect(find.text('最新记录'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(_key('library-search'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'phone file grid supports favorites, links and multi-delete with confirmation',
    (t) async {
      final app = await _start(t, 320, library: true);
      expect(app.sent('chatSearch').last['device'], app.self);
      expect(find.text('聊天记录'), findsOneWidget);
      expect(app.sent('chatSearch').last['category'], 'all');
      await _tap(t, _key('library-favorite-first'));
      expect(app.favorites, {'first'});
      await _tap(t, _key('library-category-favorites'));
      expect(find.text('second.txt'), findsNothing);
      await _tap(t, _key('library-favorite-first'));
      expect(find.text('first.txt'), findsNothing);
      await _tap(t, _key('library-category-links'));
      await _tap(t, find.text('https://example.org/page'));
      expect(app.sent('openWebLink').single['url'], 'https://example.org/page');
      await _tap(t, _key('library-category-files'));
      await _tap(t, _key('library-view'));
      expect(find.byType(SliverGrid), findsOneWidget);
      await t.longPress(find.text('first.txt'));
      await t.pumpAndSettle();
      await _tap(t, _key('library-all'));
      expect(find.text('已选 2 条'), findsOneWidget);
      await _tap(t, _key('library-delete'));
      await _tap(t, find.text('取消'));
      expect(app.sent('chatDelete'), isEmpty);
      expect(find.text('已选 2 条'), findsOneWidget);
      await _tap(t, _key('library-delete'));
      await _tap(t, find.text('确认'));
      expect(app.sent('chatDelete').single['ids'], ['first', 'second']);
      expect(find.text('暂无文件'), findsOneWidget);
      await _tap(t, _key('library-back'));
      expect(_key('chat-library-open'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Windows library forwards and drags selections in conversation order',
    (t) async {
      final app = await _start(t, 1100, library: true);
      await _tap(t, _key('library-select'));
      await _tap(t, _key('library-all'));
      await _tap(t, _key('library-forward'));
      await _tap(t, find.byKey(ValueKey<dynamic>(app.peer)));
      await _tap(t, find.text('转发到 1 个会话'));
      expect(app.sent('chatForward').single['ids'], ['first', 'second']);
      await t.pump(const Duration(seconds: 5));
      await _tap(t, _key('library-select'));
      await _tap(t, _key('library-all'));
      final mouse = await t.startGesture(
        t.getCenter(find.text('first.txt')),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveBy(const Offset(-52, 0));
      await t.pump();
      await mouse.moveTo(const Offset(1130, 205));
      await t.pump();
      await mouse.up();
      await t.pumpAndSettle();
      expect(app.sent('chatDragOut').single['ids'], ['first', 'second']);
      expect(app.sent('chatPreview'), isEmpty);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
