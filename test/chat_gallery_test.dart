import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';
import 'package:sync_everything/viewers/media/media.dart';

final _pixel = base64Decode('R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==');

class _GalleryApp {
  final String self = 'a' * 64;
  final calls = <(String, J)>[];
  final List<String> items;
  _GalleryApp(this.items);
  J file(String name) => {
    'id': name,
    'name': name,
    'kind': 'file',
    'state': 'complete',
    'mine': true,
    'peer': self,
    'at': 1770000000000,
    'size': 321,
  };
  Iterable<J> callsOf(String op) =>
      calls.where((c) => c.$1 == op).map((c) => c.$2);
  Future<J> invoke(String op, J args) async {
    calls.add((op, args));
    switch (op) {
      case 'state':
        return {
          'devices': [
            {
              'id': self,
              'platform': 'Android',
              'name': 'Device',
              'self': true,
              'online': true,
            },
          ],
          'networks': [],
          'chats': [],
        };
      case 'chatList':
        return {'messages': items.map(file).toList()};
      case 'chatThumbnail':
        return {
          'bytes': _pixel,
          if (args['id'] == 'clip.mp4') 'durationMs': 65000,
        };
      case 'chatPreview':
        return {
          'url': 'http://127.0.0.1:54321/attachment/${args['id']}',
          'name': args['id'],
          'size': _pixel.length,
        };
      case 'chatSearch':
        final index =
            items.indexOf(args['anchor']) +
            (args['direction'] == 'older' ? -1 : 1);
        return {
          'messages': [
            if (index >= 0 && index < items.length) file(items[index]),
          ],
        };
      case 'chatFavorite':
        return {'favorite': args['value']};
      default:
        return {};
    }
  }
}

Future<_GalleryApp> _mount(WidgetTester t, List<String> files) async {
  final app = _GalleryApp(files);
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(340, 825);
  addTearDown(() {
    t.view.reset();
    display.value = (eink: false, power: false);
  });
  await t.pumpWidget(SyncDesk(call: app.invoke));
  await t.pumpAndSettle();
  await t.tap(find.text('我的本地'));
  await t.pumpAndSettle();
  await t.pump(const Duration(milliseconds: 300));
  await t.pumpAndSettle();
  return app;
}

void main() {
  testWidgets('inline duration, same row cache and low power GIF still', (
    t,
  ) async {
    final app = await _mount(t, ['clip.mp4', 'motion.gif']);
    expect(find.text('01:05'), findsOneWidget);
    expect(
      app.callsOf('chatThumbnail').where((e) => e['animate'] == true),
      hasLength(1),
    );
    for (final pref in [
      (power: true, eink: false),
      (power: false, eink: true),
    ]) {
      display.value = pref;
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      await t.pumpAndSettle();
      expect(
        app
            .callsOf('chatThumbnail')
            .where((e) => e['id'] == 'motion.gif')
            .last['animate'],
        false,
      );
    }
    expect(
      app.callsOf('chatThumbnail').where((e) => e['id'] == 'clip.mp4'),
      hasLength(1),
    );
    expect(app.callsOf('chatPreview'), isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'Android photo swipe respects zoom, marks only opened files and exports current item',
    (t) async {
      await http.runWithClient(() async {
        Future<void> settle() async {
          await t.pump();
          await t.pump(const Duration(milliseconds: 380));
          await t.runAsync(() => Future<void>.delayed(Duration.zero));
          await t.pumpAndSettle(
            const Duration(milliseconds: 50),
            EnginePhase.sendSemanticsUpdate,
            const Duration(seconds: 4),
          );
        }

        final app = await _mount(t, ['older.png', 'current.png']);
        await t.tap(find.text('current.png').last);
        await settle();
        expect(find.byType(MediaView), findsOneWidget);
        expect(app.callsOf('chatPreview'), hasLength(1));
        expect(
          app
              .callsOf('chatSearch')
              .every(
                (a) =>
                    a['category'] == 'image' &&
                    a['availableOnly'] == true &&
                    a['device'] == app.self,
              ),
          isTrue,
        );
        await t.drag(find.byType(InteractiveViewer), const Offset(124, 1));
        await settle();
        expect(app.callsOf('chatPreview').last['id'], 'older.png');
        await t.tap(find.byIcon(CupertinoIcons.zoom_in));
        await t.pump();
        await t.drag(find.byType(InteractiveViewer), const Offset(-120, 0));
        await t.pumpAndSettle();
        expect(app.callsOf('chatPreview'), hasLength(2));
        await t.tap(find.bySemanticsLabel('保存或分享'));
        await t.pumpAndSettle();
        await t.tap(find.text('保存到相册'));
        await t.pumpAndSettle();
        expect(app.callsOf('chatExport').single, {
          'device': app.self,
          'id': 'older.png',
          'action': 'album',
        });
        await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await settle();
        expect(app.callsOf('chatPreview').last['id'], 'current.png');
        await t.pumpWidget(const SizedBox.shrink());
      }, () => MockClient((_) async => http.Response.bytes(_pixel, 200)));
    },
  );
  testWidgets('long press exposes favorite and mobile save actions', (t) async {
    final app = await _mount(t, ['sample.pdf']);
    await t.longPress(find.text('sample.pdf').last);
    await t.pumpAndSettle();
    await t.tap(find.text('收藏'));
    await t.pumpAndSettle();
    expect(app.callsOf('chatFavorite').single['value'], true);
    await t.longPress(find.text('sample.pdf').last);
    await t.pumpAndSettle();
    await t.tap(find.text('保存/分享'));
    await t.pumpAndSettle();
    expect(find.text('保存到相册'), findsNothing);
    await t.tap(find.text('分享给其他应用'));
    await t.pumpAndSettle();
    expect(app.callsOf('chatExport').single['action'], 'share');
    await t.pumpWidget(const SizedBox.shrink());
  });
}
