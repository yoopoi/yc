// Explicit benchmark: flutter test test/chat_ui_benchmark.dart -r expanded
// These are CPU-side widget pump times, not GPU frame timings.
import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';

void main() {
  testWidgets('large chat list refresh and Chinese filter', (tester) async {
    const count = 1000;
    final devices = <J>[
      for (int i = 0; i <= count; i++)
        {
          'id': i.toString().padLeft(64, '0'),
          'platform': i == 0 ? 'Windows' : 'Android',
          'name': '硬传设备 $i',
          'online': i % 3 == 0,
          'paired': true,
          'self': i == 0,
        },
    ];
    final chats = <J>[
      for (int i = 0; i <= count; i++)
        {
          'peer': devices[i]['id'],
          'id': 'msg-$i',
          'kind': 'text',
          'mine': false,
          'state': 'received',
          'at': 1700000000000 + i,
          'text': i == 500 ? '只匹配这一条' : '第 $i 条消息' * 12,
        },
    ];
    Future<J> call(String op, J args) async {
      if (op == 'state') {
        return {'devices': devices, 'chats': chats, 'networks': []};
      }
      if (op == 'chatList') return {'messages': <J>[]};
      return {};
    }

    tester.view.physicalSize = const Size(1200, 840);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(SyncDesk(call: call));
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey('conversation-search'));
    final samples = <int>[];
    final filters = <int>[];
    for (int i = 0; i < 13; i++) {
      final timer = Stopwatch()..start();
      await tester.pump(const Duration(milliseconds: 1150));
      await tester.pump();
      if (i >= 3) samples.add(timer.elapsedMicroseconds);
      timer.reset();
      await tester.enterText(search, '只匹配');
      await tester.pump();
      if (i >= 3) filters.add(timer.elapsedMicroseconds);
      expect(find.text('硬传设备 500'), findsOneWidget);
      expect(find.text('硬传设备 499'), findsNothing);
      await tester.enterText(search, '');
      await tester.pump();
    }
    samples.sort();
    filters.sort();
    debugPrint(
      '$count contacts, 10 rounds · refresh median ${samples[4] / 1000} ms · search median ${filters[4] / 1000} ms',
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
