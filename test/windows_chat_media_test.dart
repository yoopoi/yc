import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/viewers/media/media.dart';

void main() {
  for (final playback in [true, false]) {
    final name = playback ? '视频.MP4' : '录音.mp3';
    testWidgets('Windows chat opens $name through its scoped attachment ID', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1140, 830);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final me = 'a' * 64;
      final id = 'b' * 64;
      final opens = <J>[];
      final message = <String, dynamic>{
        'id': id,
        'kind': 'file',
        'peer': me,
        'mine': true,
        'at': DateTime.now().millisecondsSinceEpoch,
        'state': 'complete',
        'size': 12345,
        'name': name,
      };
      Future<J> call(String op, J args) async {
        switch (op) {
          case 'state':
            return {
              'devices': [
                {
                  'id': me,
                  'name': 'PC',
                  'platform': 'Windows',
                  'self': true,
                  'paired': true,
                  'online': true,
                },
              ],
              'chats': [message],
            };
          case 'chatList':
            return {
              'messages': [message],
            };
          case 'chatPreview':
            return {
              'name': name,
              'size': 12345,
              'url': 'http://127.0.0.1:12345/attachment/test',
            };
          case 'chatOpen':
            opens.add(args);
            if (!playback) throw const FormatException('无法打开文件，请检查系统默认应用');
        }
        return {};
      }

      await tester.pumpWidget(SyncDesk(call: call));
      await tester.pumpAndSettle();
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
      expect(opens.single, {'device': me, 'id': id});
      expect(find.byType(MediaView), findsNothing);
      expect(
        find.text(playback ? '已交给系统默认播放器打开' : '无法打开文件，请检查系统默认应用'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
