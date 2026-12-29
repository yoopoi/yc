import 'dart:convert';
import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/ui/nearby.dart';
import 'package:sync_everything/engine/storage.dart';

void main() {
  test(
    'moving a file never overwrites a sibling and cannot escape the share',
    () async {
      final dir = await Directory.systemTemp.createTemp('syncdesk-move');
      addTearDown(() => dir.delete(recursive: true));
      final share = Share(dir);
      await share.change('mkdir', 'documents', null);
      await share.change('mkdir', 'documents/nested', null);
      await File(await share.resolve('hello')).writeAsString('ok');
      await share.change('move', 'hello', 'documents');
      expect(
        await File(await share.resolve('documents/hello')).readAsString(),
        'ok',
      );
      await File(await share.resolve('hello')).writeAsString('second');
      await expectLater(
        share.change('move', 'hello', 'documents'),
        throwsFormatException,
      );
      await expectLater(
        share.change('move', 'hello', '..'),
        throwsFormatException,
      );
      await expectLater(
        share.change('move', 'documents', 'documents/nested'),
        throwsFormatException,
      );
      expect(await File(await share.resolve('hello')).readAsString(), 'second');
    },
  );

  for (final isOwner in [true, false]) {
    testWidgets(
      'hotspot handshake with mock native radios, hosting = $isOwner',
      (t) async {
        const radio = MethodChannel('syncdesk/native');
        const wifi = MethodChannel('syncdesk/hotspot');
        final messenger = t.binding.defaultBinaryMessenger;
        final id = 'a' * 64, peer = 'b' * 64;
        final incoming = <String>[];
        final sent = <String>[];
        final calls = <String>[];
        bool online = false;
        void receive(String kind, [Data args = const {}]) {
          incoming.add(jsonEncode({'v': 1, 'op': kind, ...args}));
        }

        messenger.setMockMethodCallHandler(radio, (c) async {
          if (c.method == 'btState') {
            final data = List.of(incoming);
            incoming.clear();
            return {
              'connected': 'Test Phone',
              'session': 's1',
              'messages': data,
            };
          }
          if (c.method == 'btSend') {
            final request = jsonDecode(c.arguments['data']);
            sent.add(request['op']);
          }
          return null;
        });
        messenger.setMockMethodCallHandler(wifi, (c) async {
          calls.add(c.method);
          return switch (c.method) {
            'status' => {'ip': '192.168.4.1'},
            'capabilities' => {
              'battery': isOwner ? 89 : 15,
              'charging': false,
              'host': true,
              'join': true,
            },
            'create' => {
              'ssid': 'test',
              'password': 'temporary',
              'security': 'wpa2',
            },
            _ => null,
          };
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(radio, null);
          messenger.setMockMethodCallHandler(wifi, null);
        });
        Future<Data> invoke(String op, Data a) async {
          if (op == 'pin') {
            expect(a['expected'], peer);
            return {'pin': '12345678'};
          }
          if (op == 'probe') return {'device': peer};
          if (op == 'state') {
            return {
              'devices': [
                {'id': peer, 'online': online, 'paired': online},
              ],
            };
          }
          if (op == 'pair') {
            expect(a['device'], peer);
            online = true;
          }
          return {};
        }

        await t.pumpWidget(
          CupertinoApp(
            home: NearbyPage(me: {'id': id}, call: invoke),
          ),
        );
        await t.pumpAndSettle();
        Future<void> tick() async {
          await t.pump(const Duration(milliseconds: 770));
          await t.pump();
        }

        await t.tap(find.text('搜索蓝牙设备'));
        await t.pump();
        receive('hello', {
          'id': peer,
          'battery': 60,
          'host': true,
          'join': true,
          'charging': false,
        });
        await tick();
        expect(sent, contains('hello'));
        expect(calls, isNot(contains('create')));
        await t.tap(find.text('同意连接并共享'));
        await t.pump();
        receive('agree', {'owner': isOwner ? id : peer});
        if (isOwner) {
          await tick();
          expect(sent, contains('join'));
          expect(calls, contains('create'));
          receive('ready');
          await tick();
          expect(sent, contains('pair'));
          online = true;
          receive('complete');
        } else {
          receive('join', {
            'ssid': 'test',
            'password': 'temporary',
            'security': 'wpa2',
          });
          await tick();
          expect(sent, contains('ready'));
          expect(calls, contains('join'));
          receive('pair', {'code': '12345678'});
        }
        await tick();
        expect(find.text('查看设备'), findsOneWidget);
        await t.pumpWidget(const SizedBox());
        await t.pump();
      },
    );
  }
}
