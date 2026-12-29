import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/mesh.dart';
import 'package:sync_everything/engine/storage.dart';

/// Use the real HTTPS and file services on two ephemeral loopback ports.
/// Only the OS shell and private platform storage are replaced in this suite.
class _Platform {
  _Platform(this.root, this.platform);
  final Directory root;
  final String platform;
  String? config;
  String? copied;
  Json? clipboard;
  int reads = 0, writes = 0;
  Completer<void>? reading;
  File file(String path) => File(p.join(root.path, path));
  Future<dynamic> invoke(String operation, Json args) async {
    switch (operation) {
      case 'info':
        return {
          'name': '$platform 设备',
          'platform': platform,
          'root': root.path,
        };
      case 'save':
        config = args['data'];
        return null;
      case 'load':
        return config;
      case 'stats':
        return {'model': platform, 'memory': 4096};
      case 'clipboardRead':
        reads++;
        await reading?.future;
        return clipboard ?? (throw const FormatException('系统剪贴板为空。'));
      case 'clipboardWrite':
        writes++;
        clipboard = args;
        return null;
      case 'copy':
        copied = args['path'];
        return null;
      case 'paste':
        if (copied == null) return 0;
        await File(copied!).copy(p.join(args['dir'], p.basename(copied!)));
        return 1;
      case 'interfaces':
        return <Json>[];
      case 'usb':
      case 'bluetooth':
        return <String>[];
      default:
        throw UnsupportedError(operation);
    }
  }
}

Future<void> _until(FutureOr<bool> Function() condition) async {
  final watch = Stopwatch()..start();
  while (!await condition()) {
    if (watch.elapsed > const Duration(seconds: 8)) {
      fail('Connection or transfer did not settle within 8 seconds');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<Json> _finished(Desk desk) async {
  late Json task;
  await _until(() async {
    task = (await desk.snapshot())['tasks'].first;
    return task['state'] != 'running';
  });
  return task;
}

Future<void> _pair(Desk a, Desk b) async {
  a.notice(b.hello, '127.0.0.1');
  await a.pair(b.id, b.issuePin());
  await _until(() async {
    await Future.wait([a.check(b.id), b.check(a.id)]);
    return a.peers[b.id]?['online'] == true && b.peers[a.id]?['online'] == true;
  });
}

void main() {
  test('multiple network prefixes and adapter-scoped subnet checks', () {
    for (final (ip, mask, net, broadcast) in [
      ('192.168.1.193', '255.255.255.0', '192.168.1.0', '192.168.1.255'),
      ('172.29.26.21', '255.255.240.0', '172.29.16.0', '172.29.31.255'),
      ('10.6.7.66', '255.255.255.192', '10.6.7.64', '10.6.7.127'),
      ('100.72.123.253', '255.255.255.252', '100.72.123.252', '100.72.123.255'),
    ]) {
      expect(privateIp(ip), isTrue);
      expect(Mesh.networkValue(ip, mask), net);
      expect(Mesh.networkValue(ip, mask, broadcast: true), broadcast);
    }
    expect(privateIp('203.0.113.5'), isFalse);
    expect(privateIp('172.32.0.10'), isFalse);
    final device = Desk((_, _) async => null, testing: true, port: 0)
      ..networks = [
        {'ip': '192.168.1.193', 'mask': '255.255.255.0'},
        {'ip': '10.6.7.66', 'mask': '255.255.255.192'},
      ]
      ..binding = '10.6.7.66';
    expect(device.onBoundNetwork('10.6.7.69'), isTrue);
    expect(device.onBoundNetwork('10.6.7.8'), isFalse);
    expect(device.onBoundNetwork('192.168.1.104'), isFalse);
  });

  test('empty and suffix ranges have unambiguous end offsets', () {
    expect(byteRange(null, 0), (0, 0));
    expect(byteRange('bytes=0-0', 0), isNull);
    expect(byteRange('bytes=0-0', 10), (0, 1));
    expect(byteRange('bytes=-3', 10), (7, 10));
    expect(byteRange('bytes=1-', 10), (1, 10));
    expect(byteRange('bytes=1-999', 10), (1, 10));
    for (final header in [
      'bytes=-',
      'bytes=2-1',
      'bytes=10-',
      'bytes=1-2,4-5',
      'bytes=-0',
    ]) {
      expect(byteRange(header, 10), isNull, reason: header);
    }
  });

  group('peer sessions', () {
    late Directory sandbox;
    late _Platform phone;
    late _Platform desktop;
    late Desk a;
    late Desk b;

    setUp(() async {
      sandbox = await Directory.systemTemp.createTemp('syncdesk-engine-');
      phone = _Platform(Directory(p.join(sandbox.path, 'a')), 'Android');
      desktop = _Platform(Directory(p.join(sandbox.path, 'b')), 'Windows');
      a = Desk(phone.invoke, testing: true, port: 0);
      b = Desk(desktop.invoke, testing: true, port: 0);
      await Future.wait([a.start(), b.start()]);
      expect(a.server?.address.address, '127.0.0.1');
      expect(b.server?.address.address, '127.0.0.1');
      expect(a.server!.port, isNot(b.server!.port));
    });
    tearDown(() async {
      await Future.wait([a.stop(), b.stop()]);
      final parent = await Directory.systemTemp.resolveSymbolicLinks();
      final root = await sandbox.resolveSymbolicLinks();
      if (p.isWithin(parent, root) &&
          p.basename(root).startsWith('syncdesk-engine-')) {
        await sandbox.delete(recursive: true);
      }
    });

    test(
      'pairing grants bidirectional read access only, writes are directional',
      () async {
        a.notice(b.hello, '127.0.0.1');
        await expectLater(a.entries(b.id, ''), throwsFormatException);
        await phone.file('phone.txt').writeAsString('手机');
        await desktop.file('pc.txt').writeAsString('电脑');
        await _pair(a, b);
        expect(a.trusted.keys, contains(b.id));
        expect(b.trusted.keys, contains(a.id));
        expect(b.pin, isNull);
        expect((await a.entries(b.id, '')).single['name'], 'pc.txt');
        expect((await b.entries(a.id, '')).single['name'], 'phone.txt');
        expect(a.peers[b.id]!['stats']['model'], 'Windows');
        await expectLater(a.change(b.id, 'mkdir', '目标'), throwsFormatException);
        await b.call('grant', {'device': a.id, 'write': true});
        await a.change(b.id, 'mkdir', '目标');
        await a.change(b.id, 'rename', '目标', '接收');
        expect(
          (await a.entries(b.id, '')).map((e) => e['name']),
          contains('接收'),
        );
        await expectLater(b.change(a.id, 'mkdir', '反向'), throwsFormatException);
        await a.change(b.id, 'trash', '接收');
        expect((await a.entries(b.id, '')).single['name'], 'pc.txt');
        await b.call('grant', {'device': a.id, 'write': false});
        await expectLater(a.change(b.id, 'mkdir', '拒绝'), throwsFormatException);
      },
    );

    test(
      'preview links forward HTTP ranges, HEAD, 416 and recent items',
      () async {
        await _pair(a, b);
        await desktop.file('示例 #1.mp4').writeAsString('0123456789');
        final data = {...(await a.entries(b.id, '')).single, 'device': b.id};
        await a.call('preview', data);
        final url = Uri.parse((await a.call('preview', data))['url']);
        expect(a.recent, hasLength(1));
        expect(a.recent.single['path'], '示例 #1.mp4');
        final client = HttpClient()..findProxy = (_) => 'DIRECT';
        addTearDown(() => client.close(force: true));
        Future<HttpClientResponse> get(
          String? range, {
          bool head = false,
        }) async {
          final q = await client.openUrl(head ? 'HEAD' : 'GET', url);
          if (range != null) q.headers.set('Range', range);
          return q.close();
        }

        final part = await get('bytes=2-5');
        expect(part.statusCode, 206);
        expect(part.headers.value('content-range'), 'bytes 2-5/10');
        expect(part.headers.value('content-type'), startsWith('video/mp4'));
        expect(await utf8.decodeStream(part), '2345');
        final head = await get(null, head: true);
        expect(head.statusCode, 200);
        expect(head.contentLength, 10);
        expect(await utf8.decodeStream(head), isEmpty);
        final bad = await get('bytes=13-');
        expect(bad.statusCode, 416);
        expect(bad.headers.value('content-range'), 'bytes */10');
        await bad.drain<void>();
        final suffix = await get('bytes=-2');
        expect(await utf8.decodeStream(suffix), '89');
        await a.call('clearRecent');
        expect(a.recent, isEmpty);
      },
    );

    test(
      'automatic receipt keeps both filenames without an approval',
      () async {
        await _pair(a, b);
        await phone.file('提交.txt').writeAsString('incoming');
        await desktop.file('提交.txt').writeAsString('original');
        await a.call('send', {
          ...(await a.entries(a.id, '')).single,
          'device': b.id,
        });
        final task = await _finished(b);
        expect(task['state'], 'complete', reason: task['error']);
        expect((await b.snapshot())['offers'], isEmpty);
        expect(await desktop.file('提交.txt').readAsString(), 'original');
        expect(await desktop.file('提交 (2).txt').readAsString(), 'incoming');
      },
    );

    test(
      'manual mode requires explicit acceptance and preserves file contents',
      () async {
        await _pair(a, b);
        await b.call('autoReceive', {'device': a.id, 'enabled': false});
        await phone.file('提交.txt').writeAsString('主动发送');
        final item = (await a.entries(a.id, '')).single;
        Future<String> offer() async {
          await a.call('send', {...item, 'device': b.id});
          final request = (await b.snapshot())['offers'].single;
          expect(request['from'], a.id);
          expect(await desktop.file('提交.txt').exists(), isFalse);
          return request['offer'];
        }

        await b.call('answer', {'offer': await offer(), 'accept': false});
        expect((await b.snapshot())['offers'], isEmpty);
        expect((await b.snapshot())['tasks'], isEmpty);
        await b.call('answer', {'offer': await offer(), 'accept': true});
        final task = await _finished(b);
        expect(task['state'], 'complete', reason: task['error']);
        expect(task['total'], utf8.encode('主动发送').length);
        expect(task['done'], task['total']);
        expect(await desktop.file('提交.txt').readAsString(), '主动发送');
        expect(b.saved['${a.id}/提交.txt']['path'], '提交.txt');
      },
    );

    test(
      'directory download, upload, empty files, recursive copy and conflicts',
      () async {
        await _pair(a, b);
        await b.change(b.id, 'mkdir', '项目');
        await b.change(b.id, 'mkdir', '项目/空文件夹');
        await b.change(b.id, 'mkdir', '项目/代码');
        await desktop.file('项目/代码/main.py').writeAsString('print(7)');
        await desktop.file('项目/data.csv').create();
        final root = (await a.entries(b.id, '')).single;
        await a.call('transfer', {...root, 'device': b.id});
        final first = await _finished(a);
        expect(first['state'], 'complete', reason: first['error']);
        expect(first['total'], 8);
        expect((await a.entries(a.id, '项目')).length, 3);
        expect(await phone.file('项目/代码/main.py').readAsString(), 'print(7)');
        expect(await phone.file('项目/data.csv').length(), 0);
        expect(a.saved, contains('${b.id}/项目/代码/main.py'));
        await a.call('transfer', {...root, 'device': b.id});
        expect((await _finished(a))['state'], 'error');
        await a.call('transfer', {
          ...root,
          'device': a.id,
          'to': a.id,
          'folder': '项目/代码',
        });
        expect((await _finished(a))['state'], 'error');
        await b.call('grant', {'device': a.id, 'write': true});
        await a.change(b.id, 'mkdir', '上传');
        await a.call('transfer', {
          ...root,
          'device': a.id,
          'to': b.id,
          'folder': '上传',
        });
        final upload = await _finished(a);
        expect(upload['state'], 'complete', reason: upload['error']);
        expect(
          await desktop.file('上传/项目/代码/main.py').readAsString(),
          'print(7)',
        );
      },
    );

    test('system clipboard is pull-only, private and bidirectional', () async {
      const value = '  窗口🌿\r\n复制测试\nhttps://example.org/  ';
      desktop.clipboard = {'kind': 'text', 'text': value, 'source': 'private'};
      final args = {'device': b.id};
      a.notice(b.hello, '127.0.0.1');
      await expectLater(a.call('clipboardPull', args), throwsFormatException);
      await _pair(a, b);
      for (final d in [a, b]) {
        expect(jsonEncode(await d.snapshot()), isNot(contains('复制测试')));
        expect(jsonEncode(await d.stats()), isNot(contains('复制测试')));
      }
      expect(desktop.reads, 0);
      expect(phone.reads, 0);
      await expectLater(a.remote(b.id, 'clipboard'), throwsFormatException);
      await expectLater(
        a.remote(b.id, 'clipboard', {'version': 1, 'path': 'arbitrary'}),
        throwsFormatException,
      );
      await expectLater(
        a.remote(b.id, 'clipboardWrite', {'kind': 'text', 'text': 'bad'}),
        throwsFormatException,
      );
      expect(desktop.reads, 0);
      expect(desktop.writes, 0);
      expect(await a.call('clipboardPull', args), {'kind': 'text', 'count': 1});
      expect(phone.clipboard, {'kind': 'text', 'text': value});
      expect(desktop.reads, 1);
      expect(phone.writes, 1);
      phone.clipboard = {'kind': 'text', 'text': '从手机复制'};
      expect(await b.call('clipboardPull', {'device': a.id}), {
        'kind': 'text',
        'count': 1,
      });
      expect(desktop.clipboard, phone.clipboard);
      expect((await a.snapshot())['tasks'], isEmpty);
      expect((await b.snapshot())['tasks'], isEmpty);
      await Future.wait([a.persist(), b.persist()]);
      for (final platform in [phone, desktop]) {
        expect(platform.config, isNot(contains('复制测试')));
        expect(platform.config, isNot(contains('从手机复制')));
      }
    });

    test(
      'clipboard supports a PNG and multiple binary files including empty files',
      () async {
        await _pair(a, b);
        final args = {'device': b.id};
        desktop.clipboard = {
          'kind': 'image',
          'data':
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
        };
        expect((await a.call('clipboardPull', args))['kind'], 'image');
        expect(phone.clipboard, desktop.clipboard);
        desktop.clipboard = {
          'kind': 'files',
          'files': [
            {'name': '空文件.txt', 'data': ''},
            {
              'name': '文件.bin',
              'data': base64Encode(
                List<int>.generate(512 * 1024, (i) => i % 256),
              ),
            },
          ],
        };
        expect(await a.call('clipboardPull', args), {
          'kind': 'files',
          'count': 2,
        });
        expect(phone.clipboard, desktop.clipboard);
        expect(await a.entries(a.id, ''), isEmpty);
        expect(await b.entries(b.id, ''), isEmpty);
      },
    );

    test(
      'clipboard read denial and revocation do not overwrite local data',
      () async {
        await _pair(a, b);
        final args = {'device': b.id};
        final original = phone.clipboard = {'kind': 'text', 'text': '保留的内容'};
        await expectLater(a.call('clipboardPull', args), throwsFormatException);
        desktop.clipboard = {'kind': 'text', 'text': '只允许授权设备访问'};
        desktop.reading = Completer<void>();
        final pending = a.call('clipboardPull', args);
        await _until(() => desktop.reads == 2);
        await expectLater(a.call('clipboardPull', args), throwsFormatException);
        await b.call('clipboardGrant', {'device': a.id, 'enabled': false});
        final blocked = expectLater(pending, throwsFormatException);
        desktop.reading!.complete();
        await blocked;
        await expectLater(a.call('clipboardPull', args), throwsFormatException);
        expect(desktop.reads, 2);
        expect(phone.writes, 0);
        expect(phone.clipboard, same(original));
        expect(
          jsonDecode(desktop.config!)['trusted'][a.id]['clipboardAllowed'],
          isFalse,
        );
        await b.call('clipboardGrant', {'device': a.id, 'enabled': true});
        await a.call('clipboardPull', args);
        expect(phone.clipboard, desktop.clipboard);
        await a.forget(b.id);
        await expectLater(a.call('clipboardPull', args), throwsFormatException);
        expect(desktop.reads, 3);
      },
    );

    test(
      'invalid clipboard input and outdated peers leave the destination intact',
      () async {
        await _pair(a, b);
        final args = {'device': b.id};
        final original = phone.clipboard = {'kind': 'text', 'text': '未变'};
        for (final invalid in <Json>[
          {'kind': 'text', 'text': '字' * 180000},
          {'kind': 'text', 'text': 'a\x00b'},
          {'kind': 'image', 'data': 'dGVzdA=='},
          {
            'kind': 'files',
            'files': [
              {'name': '../bad', 'data': 'dGVzdA=='},
            ],
          },
          {
            'kind': 'files',
            'files': [
              {'name': 'ok', 'data': 'bad!'},
            ],
          },
          {
            'kind': 'files',
            'files': [
              {'name': 'f', 'data': ''},
              {'name': 'F', 'data': ''},
            ],
          },
          {
            'kind': 'files',
            'files': List.generate(17, (i) => {'name': 'a$i', 'data': ''}),
          },
        ]) {
          desktop.clipboard = invalid;
          await expectLater(
            a.call('clipboardPull', args),
            throwsFormatException,
          );
        }
        a.peers[b.id]!['stats'].remove('clipboard');
        await expectLater(a.call('clipboardPull', args), throwsFormatException);
        a.peers[b.id]!['online'] = false;
        await expectLater(a.call('clipboardPull', args), throwsFormatException);
        expect(phone.writes, 0);
        expect(phone.clipboard, same(original));
      },
    );

    test(
      'shared clipboard describes a file and supports local and peer paste',
      () async {
        await _pair(a, b);
        await phone.file('笔记.md').writeAsString('# 周报');
        final item = (await a.entries(a.id, '')).single;
        await a.call('clip', {...item, 'system': true});
        expect(p.basename(phone.copied!), '笔记.md');
        await a.change(a.id, 'mkdir', '副本');
        expect((await a.call('paste', {'path': '副本'}))['count'], 1);
        expect(await phone.file('副本/笔记.md').readAsString(), '# 周报');
        final clip = (await b.remote(a.id, 'status'))['clip'] as Json;
        expect(clip['path'], '笔记.md');
        await b.call('transfer', {...clip, 'device': a.id});
        expect((await _finished(b))['state'], 'complete');
        expect(await desktop.file('笔记.md').readAsString(), '# 周报');
      },
    );

    test(
      'shared-root boundaries and failed writes leave no partial files',
      () async {
        await _pair(a, b);
        for (final unsafe in [
          '../file',
          'a/../b',
          '/root',
          r'C:\root',
          'C:foo',
          'a//b',
          'x.',
          'nul',
          'CON.txt',
          '.syncdesk-trash/private',
          'foo:bar',
          'a/./b',
        ]) {
          await expectLater(
            a.share.resolve(unsafe),
            throwsFormatException,
            reason: unsafe,
          );
        }
        await expectLater(a.entries(b.id, '../'), throwsFormatException);
        await expectLater(
          a.share.write('partial', Stream.value([1, 2]), 3),
          throwsFormatException,
        );
        await expectLater(
          a.share.write('large', Stream.value([1, 2]), 1),
          throwsFormatException,
        );
        expect(await phone.root.list().toList(), isEmpty);
        await a.share.write('existing', Stream.value([3]), 1);
        await expectLater(
          a.share.write('existing', Stream.value([2]), 1),
          throwsFormatException,
        );
        expect(await phone.file('existing').readAsBytes(), [3]);
      },
    );

    test(
      'a fresh desktop process restores pairing and serves its own RPC session',
      () async {
        await _pair(a, b);
        final previous = b.id;
        await b.call('grant', {'device': a.id, 'write': true});
        await b.stop();
        await a.check(previous);
        final web = await Directory(p.join(sandbox.path, 'web')).create();
        await File(p.join(web.path, 'index.html')).writeAsString('SyncDesk');
        b = Desk(desktop.invoke, testing: true, port: 0);
        await b.start(web: web);
        expect(b.id, previous);
        expect(b.trusted[a.id]['write'], isTrue);
        a.notice(b.hello, '127.0.0.1');
        await _until(() async {
          await a.check(b.id);
          return a.peers[b.id]?['online'] == true;
        });
        await a.change(b.id, 'mkdir', '重连');
        final client = HttpClient()..findProxy = (_) => 'DIRECT';
        addTearDown(() => client.close(force: true));
        final home = await (await client.getUrl(Uri.parse(b.origin))).close();
        expect(await utf8.decodeStream(home), 'SyncDesk');
        Future<HttpClientResponse> rpc({required bool signed}) async {
          final req = await client.postUrl(Uri.parse('${b.origin}/rpc'));
          req.headers.set('origin', b.origin);
          if (signed) req.headers.set('x-session', b.secret);
          req.headers.contentType = ContentType.json;
          req.write(
            jsonEncode({
              'op': 'list',
              'args': {'path': ''},
            }),
          );
          return req.close();
        }

        final denied = await rpc(signed: false);
        expect(denied.statusCode, 403);
        await denied.drain<void>();
        final response = await rpc(signed: true);
        expect(response.statusCode, 200);
        expect((await body(response))['entries'].single['name'], '重连');
      },
    );

    test('missing network adapters do not silently fall back to LAN', () async {
      for (final mode in [
        {'adapter': 'unavailable'},
        {'wired': true},
        {'bluetooth': true},
      ]) {
        await a.call('network', mode);
        expect(a.server, isNull);
        expect(a.warning, isNotEmpty);
      }
      await a.call('network');
      expect(a.server!.address.address, '127.0.0.1');
      expect(a.warning, isNull);
    });

    test(
      'two foreground phones exchange a file without a Windows peer',
      () async {
        await b.stop();
        final other = _Platform(desktop.root, 'Android');
        b = Desk(other.invoke, testing: true, port: 0);
        await b.start();
        await _pair(a, b);
        expect(b.peers[a.id]!['platform'], 'Android');
        expect(a.peers[b.id]!['platform'], 'Android');
        await other.file('hello.txt').writeAsString('hello');
        final source = (await a.entries(b.id, '')).single;
        await a.call('transfer', {...source, 'device': b.id});
        expect((await _finished(a))['state'], 'complete');
        expect(await phone.file('hello.txt').readAsString(), 'hello');
      },
    );

    test(
      'foreground sharing stops, resumes, then unpairing revokes access',
      () async {
        await _pair(a, b);
        final original = a.id;
        await a.setActive(false);
        expect(a.server, isNull);
        expect(a.peers[b.id]!['online'], isFalse);
        await expectLater(a.entries(b.id, ''), throwsFormatException);
        await b.check(a.id);
        expect(b.peers[a.id]!['online'], isFalse);
        await a.setActive(true);
        expect(a.id, original);
        b.notice(a.hello, '127.0.0.1');
        await _until(() async {
          await b.check(a.id);
          return b.peers[a.id]!['online'] == true;
        });
        expect(await b.entries(a.id, ''), isEmpty);
        await a.call('forget', {'device': b.id});
        expect(a.trusted, isNot(contains(b.id)));
        await expectLater(b.entries(a.id, ''), throwsFormatException);
        await expectLater(a.entries(b.id, ''), throwsFormatException);
      },
    );
  });
}
