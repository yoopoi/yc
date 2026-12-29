import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';
import 'package:sync_everything/ui/chat_links.dart';
import 'package:sync_everything/viewers/media/media.dart';
import 'package:sync_everything/thumbnail_format.dart';

class _App {
  final String platform;
  _App(this.platform);
  final self = 'a' * 64, peer = 'b' * 64;
  final messages = <J>[], shared = <J>[];
  final calls = <(String, J)>[];
  bool remote = false;
  bool dropped = true;
  List<String>? chatFileActions;

  Future<J> call(String op, J args) async {
    calls.add((op, args));
    switch (op) {
      case 'state':
        return {
          'chatFileActions': ?chatFileActions,
          'devices': [
            {
              'id': self,
              'platform': platform,
              'name': 'Physical device',
              'self': true,
              'online': true,
            },
            if (remote)
              {
                'id': peer,
                'name': '工作电脑',
                'paired': true,
                'online': false,
                'platform': 'Windows',
              },
            {
              'id': 'c' * 64,
              'name': '陌生设备',
              'paired': false,
              'online': true,
              'platform': 'Android',
            },
          ],
          'networks': [],
          'sharedFiles': List<J>.of(shared),
          'chats': [if (messages.isNotEmpty) messages.last],
        };
      case 'chatList':
        return {
          'messages': [
            for (final m in messages)
              if (m['peer'] == args['device']) m,
          ],
        };
      case 'chatPasteRead':
        return {
          'bytes': (await rootBundle.load(
            'assets/brand/syncdesk.png',
          )).buffer.asUint8List(),
          'name': '原始图片.png',
        };
      case 'chatDelete':
        messages.removeWhere(
          (m) =>
              m['peer'] == args['device'] &&
              (m['id'] == args['id'] ||
                  (args['ids'] as List?)?.contains(m['id']) == true),
        );
        return {};
      case 'chatDragOut':
        return {'dropped': dropped};
      case 'chatForward':
        return {
          'count':
              ((args['ids'] as List?)?.length ?? 1) *
              (args['devices'] as List).length,
          'failed': 0,
        };
      case 'renameContact':
        return {'queued': true};
      case 'removeContact':
        remote = false;
        return {};
      case 'chatPreview':
        return {
          'name': '页面.HTML',
          'size': 321,
          'url': 'http://127.0.0.1:48865/attachment/ticket',
        };
      case 'chatSend':
        messages.add({
          'id': 'note',
          'peer': args['device'],
          'mine': true,
          'text': args['text'],
          'kind': 'text',
          'state': 'sent',
          'at': DateTime.now().millisecondsSinceEpoch,
        });
        return {'count': 1};
      case 'sendShared':
        shared.clear();
        return {'count': 1};
      default:
        return {};
    }
  }
}

Future<void> _open(WidgetTester t, _App app, double width) async {
  t.view.physicalSize = Size(width, 800);
  t.view.devicePixelRatio = 1;
  addTearDown(() {
    t.view.reset();
    appearance.value = 'system';
    display.value = (eink: false, power: false);
  });
  await t.pumpWidget(SyncDesk(call: app.call));
  await t.pumpAndSettle();
  for (final unwanted in [
    '我的设备',
    '文件管理',
    '传输记录',
    '最近查看',
    'Physical device',
    '陌生设备',
  ]) {
    expect(find.text(unwanted), findsNothing);
  }
}

void main() {
  test('web links trim prose and exclude non-web destinations', () {
    expect(
      chatLinks(
        '看这里（https://example.org/a_(1)?x=2），www.example.org。',
      ).map((a) => a.url),
      ['https://example.org/a_(1)?x=2', 'https://www.example.org'],
    );
    for (final t in [
      'javascript:alert(1)',
      'file:///etc/a',
      'intent://bad',
      'https://alice:123@site.com',
      'chrome://new',
      'user@www.example.org',
      'https://a.com\\evil',
    ]) {
      expect(chatLinks(t), isEmpty, reason: t);
    }
    for (final ext in [
      'HEIC',
      'heif',
      'DNG',
      'ARW',
      'RAW',
      'NEF',
      'CR3',
      'RAF',
      'RW2',
    ]) {
      expect(supportsMedia('camera.$ext'), isTrue);
      expect(thumbnailKind('camera.$ext'), 'image');
    }
  });

  Future<void> tap(WidgetTester t, Finder finder) async {
    await t.tap(finder.last);
    await t.pumpAndSettle();
  }

  void sample(_App app, {bool files = false}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    app.messages.addAll([
      {
        'id': 'first',
        'peer': app.self,
        'mine': true,
        'at': now,
        if (files) ...{
          'name': '一号.txt',
          'size': 3,
          'kind': 'file',
          'state': 'complete',
        } else ...{
          'text': 'https://example.org/hello',
          'kind': 'text',
          'state': 'sent',
        },
      },
      {
        'id': 'second',
        'peer': app.self,
        'mine': true,
        'at': now + 1,
        'name': '二号.pdf',
        'size': 12,
        'kind': 'file',
        'state': 'complete',
      },
    ]);
  }

  for (final desktop in [false, true]) {
    testWidgets(
      'long press, multi-select, forward and confirm deletion desktop=$desktop',
      (t) async {
        final app = _App(desktop ? 'Windows' : 'Android')..remote = true;
        sample(app);
        await _open(t, app, desktop ? 1140 : 370);
        if (!desktop) await tap(t, find.text('我的本地'));
        await t.enterText(find.byType(CupertinoTextField).last, '保留草稿');
        await t.pumpAndSettle();
        await t.longPress(find.text('二号.pdf').last);
        await t.pumpAndSettle();
        expect(find.text('已选 1 条'), findsOneWidget);
        await tap(t, find.byKey(const ValueKey('select-message-first')));
        expect(find.text('已选 2 条'), findsOneWidget);
        await tap(t, find.bySemanticsLabel('批量转发'));
        expect(find.text('2 条消息，含 1 个文件'), findsWidgets);
        await tap(t, find.byKey(ValueKey<dynamic>(app.peer)));
        await tap(t, find.byKey(ValueKey<dynamic>(app.self)));
        await tap(t, find.text('转发到 2 个会话'));
        expect(app.calls.where((c) => c.$1 == 'chatForward').single.$2, {
          'device': app.self,
          'ids': ['first', 'second'],
          'devices': [app.peer, app.self],
        });
        await t.pump(const Duration(seconds: 5));
        await t.pumpAndSettle();
        expect(find.text('保留草稿'), findsOneWidget);
        if (desktop) {
          await t.tap(
            find.byType(ChatMessageText),
            buttons: kSecondaryMouseButton,
            kind: PointerDeviceKind.mouse,
          );
          await t.pumpAndSettle();
          await tap(t, find.text('多选'));
        } else {
          await t.longPress(find.byType(ChatMessageText));
          await t.pumpAndSettle();
        }
        await tap(t, find.bySemanticsLabel('全选已加载的消息'));
        expect(find.text('已选 2 条'), findsOneWidget);
        await tap(t, find.bySemanticsLabel('清空选择'));
        expect(find.text('选择消息'), findsOneWidget);
        await tap(t, find.byKey(const ValueKey('select-message-second')));
        await tap(t, find.byKey(const ValueKey('select-message-first')));
        await tap(t, find.bySemanticsLabel('批量删除'));
        expect(find.text('删除 2 条消息'), findsOneWidget);
        await tap(t, find.text('取消'));
        expect(app.calls.where((c) => c.$1 == 'chatDelete'), isEmpty);
        expect(find.text('已选 2 条'), findsOneWidget);
        await tap(t, find.bySemanticsLabel('批量删除'));
        await tap(t, find.text('确认'));
        expect(app.calls.where((c) => c.$1 == 'chatDelete').single.$2, {
          'device': app.self,
          'ids': ['first', 'second'],
        });
        expect(app.messages, isEmpty);
        expect(
          app.calls.where(
            (c) => ['openWebLink', 'chatPreview', 'chatDragOut'].contains(c.$1),
          ),
          isEmpty,
        );
        expect(find.text('保留草稿'), findsOneWidget);
        await t.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('selection exits before leaving chat desktop=$desktop', (
      t,
    ) async {
      final app = _App(desktop ? 'Windows' : 'Android');
      sample(app);
      await _open(t, app, desktop ? 1140 : 370);
      if (!desktop) await tap(t, find.text('我的本地'));
      await t.longPress(find.byType(ChatMessageText));
      await t.pumpAndSettle();
      if (desktop) {
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
      } else {
        await t.binding.handlePopRoute();
      }
      await t.pumpAndSettle();
      expect(find.text('已选 1 条'), findsNothing);
      expect(find.byType(ChatMessageText), findsOneWidget);
      if (!desktop) {
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
        expect(find.byType(ChatMessageText), findsNothing);
      }
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('macOS host can opt into Finder reveal without enabling drag', (
    t,
  ) async {
    final app = _App('macOS')..chatFileActions = ['reveal'];
    sample(app, files: true);
    await _open(t, app, 1120);
    expect(find.byKey(const ValueKey('chat-drop-zone')), findsNothing);
    expect(find.bySemanticsLabel('在资源管理器中查看'), findsNothing);
    await tap(t, find.bySemanticsLabel('在 Finder 中显示'));
    expect(app.calls.where((c) => c.$1 == 'chatReveal'), hasLength(1));
    await t.enterText(find.byType(CupertinoTextField).last, '来自 Mac');
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(
      app.calls.where((c) => c.$1 == 'chatSend').single.$2['text'],
      '来自 Mac',
    );
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Windows copies file drags outside once, even without peers', (
    t,
  ) async {
    final app = _App('Windows');
    sample(app, files: true);
    await _open(t, app, 1140);
    Future<void> drag(Offset point) async {
      final pointer = await t.startGesture(
        t.getCenter(find.text('二号.pdf').last),
        kind: PointerDeviceKind.mouse,
      );
      await pointer.moveBy(const Offset(-35, 0));
      await t.pump();
      await pointer.moveTo(point);
      await t.pump();
      await pointer.moveBy(const Offset(0, 8));
      await pointer.up();
      await t.pumpAndSettle();
    }

    await drag(const Offset(1160, 500));
    expect(app.calls.where((c) => c.$1 == 'chatDragOut').single.$2, {
      'device': app.self,
      'ids': ['second'],
    });
    await t.longPress(find.text('二号.pdf').last);
    await t.pumpAndSettle();
    await tap(t, find.byKey(const ValueKey('select-message-first')));
    expect(find.text('已选 2 条'), findsOneWidget);
    app.dropped = false;
    await drag(const Offset(-12, 200));
    expect(find.text('已选 2 条'), findsOneWidget);
    app.dropped = true;
    await drag(const Offset(630, -1));
    final exports = app.calls.where((c) => c.$1 == 'chatDragOut');
    expect(exports, hasLength(3));
    expect(exports.last.$2, {
      'device': app.self,
      'ids': ['first', 'second'],
    });
    expect(find.text('已选 2 条'), findsNothing);
    expect(
      app.calls.where(
        (c) => ['chatForward', 'chatPreview', 'chatDelete'].contains(c.$1),
      ),
      isEmpty,
    );
    expect(app.messages, hasLength(2));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'selected text and files drag to an offline chat without exporting',
    (t) async {
      final app = _App('Windows')..remote = true;
      sample(app);
      await _open(t, app, 1100);
      await t.longPress(find.text('二号.pdf').last);
      await t.pumpAndSettle();
      await tap(t, find.byKey(const ValueKey('select-message-first')));
      final pointer = await t.startGesture(
        t.getCenter(find.text('二号.pdf').last),
        kind: PointerDeviceKind.mouse,
      );
      await pointer.moveBy(const Offset(-65, 0));
      await t.pump();
      await pointer.moveTo(
        t.getCenter(find.byKey(ValueKey('forward-target-${app.peer}'))),
      );
      await t.pump();
      await pointer.up();
      await t.pumpAndSettle();
      expect(app.calls.where((c) => c.$1 == 'chatForward').single.$2, {
        'device': app.self,
        'ids': ['first', 'second'],
        'devices': [app.peer],
      });
      expect(app.calls.where((c) => c.$1 == 'chatDragOut'), isEmpty);
      expect(find.text('已选 2 条'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final system in ['Windows', 'Android']) {
    testWidgets('drag text and file to an offline contact on $system', (
      t,
    ) async {
      final app = _App(system)..remote = true;
      final desktop = system == 'Windows';
      final now = DateTime.now().millisecondsSinceEpoch;
      app.messages.addAll([
        {
          'id': 'body',
          'peer': app.self,
          'mine': true,
          'kind': 'text',
          'text': '从这里拖动',
          'at': now,
          'state': 'sent',
        },
        {
          'id': 'doc',
          'peer': app.self,
          'mine': true,
          'kind': 'file',
          'name': '拖动文件.dat',
          'at': now,
          'state': 'complete',
          'size': 321,
        },
      ]);
      await _open(t, app, desktop ? 1140 : 370);
      if (!desktop) {
        await t.tap(find.text('我的本地'));
        await t.pumpAndSettle();
      }
      for (final (source, id) in [
        (find.byType(ChatMessageText), 'body'),
        (find.text('拖动文件.dat'), 'doc'),
      ]) {
        final start = t.getCenter(source.last);
        final drag = await t.startGesture(
          start,
          kind: desktop ? PointerDeviceKind.mouse : PointerDeviceKind.touch,
        );
        await drag.moveBy(const Offset(-60, 0));
        await t.pumpAndSettle();
        final target = find.byKey(ValueKey('forward-target-${app.peer}'));
        expect(target, findsOneWidget);
        await drag.moveTo(t.getCenter(target));
        await t.pump();
        await drag.up();
        await t.pumpAndSettle();
        expect(app.calls.where((c) => c.$1 == 'chatForward').last.$2, {
          'device': app.self,
          'id': id,
          'devices': [app.peer],
        });
        await t.pump(const Duration(seconds: 5));
        await t.pumpAndSettle();
      }
      expect(app.calls.where((c) => c.$1 == 'chatForward'), hasLength(2));
      expect(app.calls.where((c) => c.$1 == 'chatPreview'), isEmpty);
      await t.pumpWidget(const SizedBox.shrink());
    });
    testWidgets(
      'contact menu, link, forward, delete and local preview on $system',
      (t) async {
        final app = _App(system)..remote = true;
        final desktop = system == 'Windows';
        final now = DateTime.now().millisecondsSinceEpoch;
        app.messages.addAll([
          {
            'id': 'web',
            'peer': app.peer,
            'mine': false,
            'kind': 'text',
            'text': 'https://example.com/a',
            'at': now,
            'state': 'received',
          },
          {
            'id': 'document',
            'peer': app.peer,
            'mine': false,
            'kind': 'file',
            'name': '页面.HTML',
            'at': now,
            'state': 'complete',
            'size': 321,
          },
        ]);
        await _open(t, app, desktop ? 1140 : 370);
        Future<void> menu(Finder finder) async {
          if (desktop) {
            await t.tap(
              finder.first,
              buttons: kSecondaryMouseButton,
              kind: PointerDeviceKind.mouse,
            );
          } else {
            await t.longPress(finder.first);
          }
          await t.pumpAndSettle();
        }

        Future<void> tap(Finder f) async {
          await t.tap(f.last);
          await t.pumpAndSettle();
        }

        await menu(find.text('工作电脑'));
        expect(find.text('删除好友'), findsOneWidget);
        await tap(find.text('修改设备名称'));
        await t.enterText(find.byType(CupertinoTextField).last, '新的名字');
        await t.testTextInput.receiveAction(TextInputAction.done);
        await t.pumpAndSettle();
        expect(app.calls.where((c) => c.$1 == 'renameContact').single.$2, {
          'device': app.peer,
          'name': '新的名字',
        });
        await tap(find.text('工作电脑'));
        await t.pump(const Duration(seconds: 5));
        await t.pumpAndSettle();
        await tap(find.byType(ChatMessageText));
        expect(
          app.calls.where((c) => c.$1 == 'openWebLink').single.$2['url'],
          'https://example.com/a',
        );
        await menu(find.text('页面.HTML'));
        await tap(find.text('转发'));
        await tap(find.byKey(ValueKey<dynamic>(app.self)));
        await tap(find.text('转发到 1 个会话'));
        expect(app.calls.where((c) => c.$1 == 'chatForward').single.$2, {
          'device': app.peer,
          'id': 'document',
          'devices': [app.self],
        });
        if (!desktop) {
          await tap(find.text('页面.HTML'));
          expect(
            app.calls.where((c) => c.$1 == 'openHtmlFile').single.$2['url'],
            'http://127.0.0.1:48865/attachment/ticket',
          );
        }
        await menu(find.text('页面.HTML'));
        await tap(find.text('删除'));
        await tap(find.text('确认'));
        expect(app.messages.length, 1);
        expect(app.calls.where((c) => c.$1 == 'chatDelete').single.$2, {
          'device': app.peer,
          'id': 'document',
        });
        await menu(find.byType(ChatMessageText));
        expect(find.text('删除'), findsOneWidget);
        expect(find.text('转发'), findsOneWidget);
        await tap(find.text('删除'));
        await tap(find.text('确认'));
        expect(app.messages, isEmpty);
        await t.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('Ctrl+V previews an image before sending and retains text', (
    t,
  ) async {
    final app = _App('Windows');
    await _open(t, app, 1120);
    await t.enterText(find.byType(CupertinoTextField).last, '保留草稿');
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyV);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pumpAndSettle();
    expect(app.calls.where((c) => c.$1 == 'chatPasteRead'), hasLength(1));
    expect(app.calls.where((c) => c.$1 == 'chatPasteSend'), isEmpty);
    expect(find.text('保存到我的本地'), findsOneWidget);
    await t.tap(find.bySemanticsLabel('保存图片'));
    await t.pumpAndSettle();
    final args = app.calls.where((c) => c.$1 == 'chatPasteSend').single.$2;
    expect(args['name'], '原始图片.png');
    expect(args['device'], app.self);
    expect(find.text('保留草稿'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'phone opens the chat list and saves private notes with no peers',
    (t) async {
      final app = _App('Android');
      await _open(t, app, 320);
      expect(find.text('聊天'), findsOneWidget);
      expect(find.text('我的本地'), findsOneWidget);
      await t.tap(find.text('我的本地'));
      await t.pumpAndSettle();
      expect(find.text('随手保存'), findsOneWidget);
      await t.enterText(find.byType(CupertinoTextField), '记在这里');
      await t.pump();
      await t.tap(find.byIcon(I.check).last);
      await t.pumpAndSettle();
      expect(find.text('已保存'), findsOneWidget);
      expect(app.messages.single['peer'], app.self);
      await t.tap(find.byIcon(I.paperclip));
      await t.pumpAndSettle();
      expect(app.calls.where((c) => c.$1 == 'chatImport').single.$2, {
        'device': app.self,
      });
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.text('聊天'), findsOneWidget);
      expect(find.text('记在这里'), findsOneWidget);
      await t.tap(find.byIcon(I.circlePlus));
      await t.pumpAndSettle();
      expect(find.text('陌生设备'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'native Windows opens local pane, handles Enter, preserves offline peer and keyboard focus',
    (t) async {
      final app = _App('Windows')..remote = true;
      await _open(t, app, 1090);
      expect(find.text('我的本地'), findsNWidgets(2));
      expect(
        t.getTopLeft(find.text('我的本地').first).dy,
        lessThan(t.getTopLeft(find.text('工作电脑')).dy),
      );
      final entry = find.byType(CupertinoTextField).last;
      await t.enterText(entry, 'local');
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(app.messages.single['peer'], app.self);
      await t.tap(find.text('工作电脑'));
      await t.pumpAndSettle();
      expect(find.text('离线 · 上线后自动发送'), findsOneWidget);
      await t.tap(find.byIcon(I.settings));
      await t.pumpAndSettle();
      expect(find.text('墨水屏模式'), findsOneWidget);
      expect(find.text('省电模式'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'sharing makes local saving explicit and supports multiple offline destinations',
    (t) async {
      final app = _App('Android')..remote = true;
      app.shared.add({'path': 'inbox/1', 'name': 'page.pdf', 'size': 42});
      await _open(t, app, 360);
      expect(find.text('选择会话'), findsOneWidget);
      expect(find.text('请选择会话'), findsOneWidget);
      await t.tap(find.byKey(ValueKey<dynamic>(app.self)));
      await t.pumpAndSettle();
      expect(find.text('保存到我的本地'), findsOneWidget);
      await t.tap(find.byKey(ValueKey<dynamic>(app.peer)));
      await t.pumpAndSettle();
      await t.tap(find.text('发送到 2 个会话'));
      await t.pumpAndSettle();
      expect(app.calls.where((c) => c.$1 == 'sendShared').single.$2, {
        'devices': [app.self, app.peer],
        'paths': ['inbox/1'],
      });
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
