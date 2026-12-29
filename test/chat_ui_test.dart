import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

void main() {
  for (final (width, mode) in [
    (320.0, 'paper'),
    (390.0, 'dark'),
    (910.0, 'light'),
    (1240.0, 'dark'),
  ]) {
    testWidgets(
      'Chat at $width ($mode) handles menus, retry, files and offline drafts',
      (tester) async {
        tester.view.physicalSize = Size(width, 860);
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.reset();
          appearance.value = 'system';
          display.value = (eink: false, power: false);
        });
        final peer = 'abc' * 16;
        final now = DateTime.now().millisecondsSinceEpoch;
        final messages = <J>[
          {
            'id': 'first',
            'peer': peer,
            'mine': false,
            'kind': 'text',
            'at': now - 330000,
            'state': 'received',
            'text': '收到第一条消息',
          },
          {
            'id': 'retry',
            'peer': peer,
            'mine': true,
            'kind': 'text',
            'at': now - 1000,
            'state': 'error',
            'text': '需要重试',
          },
          {
            'id': 'file',
            'peer': peer,
            'mine': false,
            'kind': 'file',
            'at': now,
            'state': 'waiting',
            'name': '说明.md',
            'size': 100,
            'offer': 'one',
          },
        ];
        final requests = <(String, J)>[];
        bool online = true;
        final jobs = <J>[];
        String? clipboard;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (method) async {
            if (method.method == 'Clipboard.setData') {
              clipboard = method.arguments['text'];
            }
            return null;
          },
        );
        final path = 'private/chat/history/' * 8;
        Future<J> mock(String op, J args) async {
          requests.add((op, args));
          switch (op) {
            case 'state':
              return {
                'eink': mode == 'paper',
                'theme': mode == 'paper' ? 'dark' : mode,
                'devices': [
                  {
                    'id': 'self' * 12,
                    'self': true,
                    'paired': true,
                    'name': 'Local',
                    'platform': 'Windows',
                    'online': true,
                    'stats': <String, dynamic>{},
                  },
                  for (final id in [peer, '123' * 16])
                    {
                      'id': id,
                      'name': 'Same phone',
                      'paired': true,
                      'online': online,
                      'platform': 'Android',
                      'stats': <String, dynamic>{},
                    },
                ],
                'chatRoot': path,
                'chats': [messages.last],
                'offers': [],
                'tasks': jobs,
                'root': 'home',
                'networks': [],
              };
            case 'chatList':
              return {
                'messages': [
                  for (final m in messages)
                    if (m['peer'] == args['device']) J.from(m),
                ],
              };
            case 'chatRetry':
              messages[1]['state'] = 'sent';
              return {'id': args['id']};
            case 'answer':
              messages.last.remove('offer');
              jobs.add({
                'chat': true,
                'from': peer,
                'to': 'self' * 12,
                'receipt': 'file',
                'key': 'rx',
                'done': 37,
                'total': 100,
                'state': 'reconnecting',
              });
              return {};
            case 'chatSend':
              messages.add({
                'id': 'new',
                'peer': peer,
                'mine': true,
                'kind': 'text',
                'at': now + 1,
                'state': 'sending',
                'text': args['text'],
              });
              return {'id': 'new'};
            default:
              return {};
          }
        }

        await tester.pumpWidget(SyncDesk(call: mock));
        await tester.pumpAndSettle();
        Future<void> tap(Finder f) async {
          await tester.tap(f.first);
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
        }

        await tap(find.text('ABCABC'));
        expect(find.text('收到第一条消息'), findsOneWidget);
        expect(find.textContaining(path), findsNothing);
        if (width >= 1200) {
          await tap(find.byIcon(I.ellipsis));
          await tap(find.text('复制聊天目录'));
          expect(clipboard, path);
          final entry = find.byType(CupertinoTextField).last;
          await tester.enterText(entry, '尚未发送的内容');
          await tap(find.text('123123'));
          expect(
            tester.widget<CupertinoTextField>(entry).controller!.text,
            isEmpty,
          );
          await tap(find.text('ABCABC'));
          expect(
            tester.widget<CupertinoTextField>(entry).controller!.text,
            '尚未发送的内容',
          );
          await tester.enterText(entry, '');
        }
        if (width >= 900) {
          await tester.tap(
            find.text('收到第一条消息'),
            buttons: kSecondaryMouseButton,
            kind: PointerDeviceKind.mouse,
          );
        } else {
          await tester.longPress(find.text('收到第一条消息'));
        }
        await tester.pumpAndSettle();
        await tap(find.text('复制消息'));
        expect(clipboard, '收到第一条消息');
        await tap(find.bySemanticsLabel('重试发送'));
        expect(requests.where((c) => c.$1 == 'chatRetry').single.$2, {
          'device': peer,
          'id': 'retry',
        });
        expect(find.text('已送达'), findsOneWidget);
        await tap(find.bySemanticsLabel('接收'));
        expect(requests.where((c) => c.$1 == 'answer').single.$2, {
          'offer': 'one',
          'accept': true,
        });
        expect(find.textContaining('断线重连中'), findsOneWidget);
        expect(find.textContaining('37%'), findsOneWidget);
        jobs.single.addAll({'done': 100, 'state': 'complete'});
        messages.last['state'] = 'complete';
        await tester.pump(const Duration(seconds: 6));
        await tester.pumpAndSettle();
        expect(find.text('打开附件'), findsNothing);
        await tap(find.bySemanticsLabel('在资源管理器中查看'));
        expect(requests.where((c) => c.$1 == 'chatReveal').single.$2, {
          'device': peer,
          'id': 'file',
        });
        await tap(find.text('说明.md'));
        expect(requests.where((c) => c.$1 == 'chatPreview').single.$2, {
          'device': peer,
          'id': 'file',
        });
        expect(requests.where((c) => c.$1 == 'chatOpen'), isEmpty);
        online = false;
        await tester.pump(const Duration(seconds: 6));
        await tester.pumpAndSettle();
        expect(find.textContaining('离线'), findsWidgets);
        final input = find.byType(CupertinoTextField).last;
        if (width < 400) {
          tester.view.viewInsets = const FakeViewPadding(bottom: 450);
        }
        await tester.enterText(input, '等待重连的消息');
        await tester.pumpAndSettle();
        await tap(find.byIcon(I.send).last);
        expect(requests.where((c) => c.$1 == 'chatSend').single.$2, {
          'device': peer,
          'text': '等待重连的消息',
        });
        expect(find.text('等待上线'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      },
    );
  }
}
