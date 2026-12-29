import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/nearby.dart';

void main() {
  test('hotspot decision is symmetric and requires compatible roles', () {
    const a = {
      'id': 'a',
      'host': true,
      'join': true,
      'battery': 95,
      'charging': false,
    };
    const b = {
      'id': 'b',
      'host': true,
      'join': true,
      'battery': 33,
      'charging': true,
    };
    expect(hotspotOwner(a, b), 'b');
    expect(hotspotOwner(b, a), 'b');
    expect(hotspotOwner({...a, 'join': false}, b), 'a');
    expect(hotspotOwner({...a, 'join': false}, {...b, 'join': false}), isNull);
    expect(hotspotOwner(a, {...a, 'id': 'b'}), 'a');
  });
  for (final width in [360.0, 820.0, 1160.0]) {
    testWidgets(
      'browse peers, filter, multi-send and network settings at $width',
      (t) async {
        t.view.physicalSize = Size(width, 850);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        J? batch;
        final devices = [
          for (final name in ['Phone', 'Office', 'Home'])
            {
              'id': name * 15,
              'platform': name == 'Phone' ? 'Android' : 'Windows',
              'name': name,
              'self': name == 'Phone',
              'paired': true,
              'host': '10.0.0.2',
              'online': true,
              'stats': {
                'memory': 45884888,
                'total': 4534434343,
                'free': 343434,
                'available': 44325,
                'cpu': 'Demo',
                'load': 0.23,
                'writable': true,
              },
            },
        ];
        Future<J> mock(String op, J args) async {
          if (op == 'state') {
            return {
              'devices': devices,
              'tasks': [],
              'offers': [],
              'networks': [],
              'root': 'home',
            };
          }
          if (op == 'list') {
            return {
              'entries': [
                for (final name in ['music', 'foo.py'])
                  {
                    'path': name,
                    'name': name,
                    'dir': name == 'music',
                    'time': 123,
                    'size': 980,
                  },
              ],
            };
          }
          if (op == 'sendMany') batch = args;
          return {};
        }

        await t.pumpWidget(SyncDesk(call: mock, home: Workspace(call: mock)));
        await t.pumpAndSettle();
        Future<void> tap(String title) async {
          final f = find.text(title).last;
          await t.ensureVisible(f);
          await t.pumpAndSettle();
          await t.tap(f);
          await t.pumpAndSettle();
        }

        await tap('Office');
        expect(find.text('浏览文件'), findsOneWidget);
        await tap('浏览文件');
        expect(find.text('foo.py'), findsOneWidget);
        await t.enterText(find.byType(CupertinoTextField).first, 'foo');
        await t.pumpAndSettle();
        expect(find.text('music'), findsNothing);
        await tap('我的设备');
        await tap('发送文件');
        await tap('foo.py');
        await tap('发送');
        await tap('全选');
        await tap('发送给 2 台设备');
        expect(batch?['devices'], hasLength(2));
        expect(batch?['items'], hasLength(1));
        await tap('我的设备');
        await tap('连接方式');
        expect(find.text('允许本机中继'), findsOneWidget);

        await t.pumpWidget(const SizedBox());
        await t.pumpAndSettle();
      },
    );
  }
}
