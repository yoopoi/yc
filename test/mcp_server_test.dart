import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/mcp/server.dart';
import 'package:sync_everything/mcp/tools.dart';
import 'package:sync_everything/mcp/access.dart';

McpJson _request(String method, [McpJson params = const {}, int id = 1]) => {
  'jsonrpc': '2.0',
  'id': id,
  'method': method,
  'params': params,
};
McpJson get _hello => _request('initialize', {
  'protocolVersion': '2025-06-18',
  'clientInfo': {'name': 'fixture', 'version': '1'},
  'capabilities': <String, dynamic>{},
});
McpJson get _write => _request('tools/call', {
  'name': 'syncdesk_send_text',
  'arguments': {
    'devices': ['local'],
    'text': '测试文本',
  },
});
void main() {
  test(
    'legacy handshake, no notification output, no raw RPC forwarding',
    () async {
      final names = <String>[];
      final server = McpServer((name, args) async {
        names.add(name);
        return {'saved': args['text']};
      });
      expect((await server.handle(_write))?['error']['code'], -32002);
      expect(
        (await server.handle(_hello))?['result']['protocolVersion'],
        '2025-06-18',
      );
      expect(
        await server.handle({
          'jsonrpc': '2.0',
          'method': 'notifications/initialized',
        }),
        isNull,
      );
      expect(
        (await server.handle(_request('tools/list')))?['result']['tools'],
        hasLength(7),
      );
      for (final method in [
        'terminalStart',
        'mcpAccess',
        'pairAnswer',
        'invoke',
        'chatOpen',
      ]) {
        expect(
          (await server.handle(
            _request('tools/call', {'name': method}),
          ))?['error']['code'],
          -32602,
        );
      }
      final out = (await server.handle(_write))!['result'];
      expect(out['structuredContent']['saved'], '测试文本');
      expect(
        jsonDecode(out['content'].single['text']),
        out['structuredContent'],
      );
      expect(names, ['syncdesk_send_text']);
    },
  );

  test('modern metadata, version rejection and read-only stdio', () async {
    final server = McpServer(
      (name, args) async => fail('Read-only calls may not send'),
      readOnly: true,
    );
    const key = 'io.modelcontextprotocol/protocolVersion';
    const modern = {
      '_meta': {key: '2026-07-28'},
    };
    final info = (await server.handle(
      _request('server/discover', modern),
    ))!['result'];
    expect(info['resultType'], 'complete');
    expect(info['supportedVersions'], contains('2026-07-28'));
    expect(
      (await server.handle(_request('tools/list', modern)))?['result']['tools'],
      hasLength(5),
    );
    final request = _write;
    request['params'].addAll(modern);
    expect((await server.handle(request))?['error']['code'], -32602);
    expect(
      (await server.handle(
        _request('tools/list', {
          '_meta': {key: 'bad'},
        }),
      ))?['error']['code'],
      -32022,
    );
  });

  test(
    'invalid UTF8, oversized records, split unicode and cancellation',
    () async {
      final active = Completer<McpJson>();
      final server = McpServer((name, args) => active.future);
      await server.handle(_hello);
      final request = server.handle(_write);
      await server.handle({
        'jsonrpc': '2.0',
        'method': 'notifications/cancelled',
        'params': {'requestId': 1},
      });
      active.complete({'ok': true});
      expect(await request, isNull);
      final replies = <McpJson>[];
      final ping = utf8.encode(
        '${jsonEncode(_request('ping', {'extra': '硬传'}, 42))}\n',
      );
      await server.serve(
        Stream.fromIterable([
          [255, 10],
          [...List.filled(1024 * 1024 + 1, 32), 10],
          for (final byte in ping) [byte],
        ]),
        (frame) => replies.add(jsonDecode(utf8.decode(frame))),
      );
      expect(replies.where((r) => r.containsKey('error')), hasLength(2));
      expect(replies.last, {'jsonrpc': '2.0', 'id': 42, 'result': {}});
    },
  );

  test(
    'desktop permissions start closed and deny writes even with unfiltered stdio',
    () async {
      final calls = <String>[];
      final policy = McpAccess(
        invoke: (name, args) async {
          calls.add(name);
          return {};
        },
        save: (mode) async {},
      );
      await expectLater(
        policy.dispatch('syncdesk_list_chats', {}),
        throwsFormatException,
      );
      await policy.restore('unexpected');
      expect(policy.mode, 'off');
      await policy.close();
      expect(calls, isEmpty);
    },
  );

  test(
    'Windows session transitions read, write, disabled in a temporary profile',
    () async {
      // Never start a bridge using a real account directory in the test runner.
      final calls = <String>[], modes = <String>[];
      final folder = await Directory.systemTemp.createTemp(
        'yingchuan-mcp-policy-',
      );
      final policy = McpAccess(
        invoke: (name, args) async {
          calls.add(name);
          return {};
        },
        save: (mode) async {
          modes.add(mode);
        },
        directory: folder,
      );
      try {
        await policy.change('read');
        await policy.dispatch('syncdesk_list_chats', {});
        await expectLater(
          policy.dispatch('syncdesk_send_files', {}),
          throwsFormatException,
        );
        await policy.change('write');
        await policy.dispatch('syncdesk_send_text', {});
        await policy.change('off');
        await expectLater(
          policy.dispatch('syncdesk_list_devices', {}),
          throwsFormatException,
        );
        expect(calls, ['syncdesk_list_chats', 'syncdesk_send_text']);
        expect(modes, ['read', 'write', 'off']);
      } finally {
        await policy.close();
        await folder.delete(recursive: true);
      }
    },
    skip: !Platform.isWindows,
  );
}
