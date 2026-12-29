import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/bridge/windows_store.dart';
import 'package:sync_everything/mcp/local_bridge.dart';

void main() {
  if (!Platform.isWindows) return;
  late Directory sandbox;
  late LocalBridgeHost host;
  late LocalBridgeClient client;
  late WindowsStore store;
  int calls = 0;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('syncdesk-mcp-');
    store = WindowsStore(directory: sandbox);
    calls = 0;
    host = LocalBridgeHost(
      directory: sandbox,
      invoke: (tool, args) async {
        calls++;
        if (tool == 'unknown') throw const FormatException('未知工具');
        if (tool == 'crash') throw StateError('sensitive internal value');
        return {'tool': tool, 'args': args};
      },
    );
    client = LocalBridgeClient(directory: sandbox);
  });

  tearDown(() async {
    await host.close();
    final path = await sandbox.resolveSymbolicLinks();
    if (p.dirname(path) == await Directory.systemTemp.resolveSymbolicLinks() &&
        p.basename(path).startsWith('syncdesk-mcp-')) {
      await sandbox.delete(recursive: true);
    }
  });

  test(
    'Windows desktop starts, handles Unicode, and rotates its endpoint credentials',
    () async {
      await expectLater(client.call('ping', {}), throwsFormatException);
      await host.start();
      final state = jsonDecode((await store.load())!);
      final encrypted = await File(
        p.join(sandbox.path, 'settings.dpapi'),
      ).readAsBytes();
      expect(latin1.decode(encrypted), isNot(contains(state['token'])));
      final result = await client.call('echo', {'text': '我的本地 📱'});
      expect(result, {
        'tool': 'echo',
        'args': {'text': '我的本地 📱'},
      });
      await expectLater(
        client.call('unknown', {}),
        throwsA(predicate((e) => e is FormatException && e.message == '未知工具')),
      );
      await expectLater(
        client.call('crash', {}),
        throwsA(
          predicate(
            (e) => e is FormatException && !e.message.contains('sensitive'),
          ),
        ),
      );
      await host.close();
      await expectLater(client.call('ping', {}), throwsFormatException);
      await host.start();
      final next = jsonDecode((await store.load())!);
      expect(next['pin'], isNot(state['pin']));
      expect(next['token'], isNot(state['token']));
      await client.call('ping', {});
      expect(calls, 4);
    },
  );

  test(
    'Cross-origin requests, missing auth and oversized messages never reach tools',
    () async {
      await host.start();
      final state = jsonDecode((await store.load())!);
      Future<int> post({
        bool browser = false,
        bool authorized = true,
        bool large = false,
      }) async {
        final http = HttpClient()
          ..badCertificateCallback = ((_, _, _) => true)
          ..findProxy = ((_) => 'DIRECT');
        try {
          final q = await http.postUrl(
            Uri(
              scheme: 'https',
              host: '127.0.0.1',
              port: state['port'],
              path: '/mcp/call',
            ),
          );
          q.headers.contentType = ContentType.json;
          if (authorized) {
            q.headers.set('authorization', "Bearer ${state['token']}");
          }
          if (browser) q.headers.set('origin', 'https://example.invalid');
          final data = utf8.encode(
            jsonEncode({
              'tool': 'ping',
              'args': large ? {'text': 'a' * (1024 * 1024)} : {},
            }),
          );
          q.contentLength = data.length;
          q.add(data);
          final response = await q.close();
          expect(response.headers['access-control-allow-origin'], isNull);
          await response.drain<void>();
          return response.statusCode;
        } finally {
          http.close(force: true);
        }
      }

      expect(await post(authorized: false), 403);
      expect(await post(browser: true), 403);
      expect(await post(large: true), 400);
      await expectLater(
        client.call('test', {'text': 'a' * (1024 * 1024)}),
        throwsFormatException,
      );
      expect(calls, 0);
    },
  );

  test(
    'An unrelated TLS listener cannot receive the token or arguments from a stale descriptor',
    () async {
      await host.start();
      final state = jsonDecode((await store.load())!);
      await host.close();
      final other = LocalBridgeHost(
        directory: sandbox,
        invoke: (_, _) async {
          calls++;
          return {};
        },
      );
      await other.start();
      try {
        final fresh = jsonDecode((await store.load())!);
        // The old certificate pin must still fail when the new server would
        // accept this token. A mismatching pin cannot fall back to bearer auth.
        fresh['pin'] = state['pin'];
        await store.save(jsonEncode(fresh));
        await expectLater(
          client.call('test', {'text': 'sample'}),
          throwsFormatException,
        );
        expect(calls, 0);
      } finally {
        await other.close();
      }
    },
  );
}
