import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

// These are real pinned TLS peers. Hold one specific HTTP stream open after
// writing a prefix, so tests can switch networks without depending on disk speed.
class _Endpoint extends Desk {
  _Endpoint(super.native) : super(testing: true, port: 0);
  final ranges = <String>[];
  String? holdFor;
  final release = Completer<void>();
  bool delayPut = false;
  final uploads = <int>[];
  @override
  Future<void> servePeer(HttpRequest q, String key, bool writable) async {
    if (q.uri.path == '/file' && q.method == 'GET') {
      final range = q.headers.value('range') ?? '';
      ranges.add(range);
      final path = q.uri.queryParameters['path']!;
      if (key == holdFor && path.endsWith('.bin')) {
        holdFor = null;
        final file = File(await share.resolve(path));
        final size = await file.length();
        final r = q.response;
        r.statusCode = 206;
        r.headers.set(
          'x-sync-time',
          (await file.lastModified()).millisecondsSinceEpoch,
        );
        r.headers.set('content-range', 'bytes 0-${size - 1}/$size');
        r.contentLength = size;
        await r.addStream(file.openRead(0, 512 * 1024));
        await r.flush();
        await release.future.timeout(
          const Duration(seconds: 12),
          onTimeout: () {},
        );
        return;
      }
    }
    if (q.uri.path == '/upload') {
      uploads.add(int.parse(q.headers.value('x-sync-offset')!));
    }
    return super.servePeer(q, key, writable);
  }

  Stream<List<int>> _throttle(Stream<List<int>> input) async* {
    var n = 0;
    await for (final chunk in input) {
      yield chunk;
      n += chunk.length;
      if (n >= 1024 * 1024 && delayPut) {
        delayPut = false;
        await release.future.timeout(
          const Duration(seconds: 12),
          onTimeout: () {},
        );
      }
    }
  }

  @override
  Future<HttpClientResponse> request(
    String key,
    String op, {
    Json? data,
    String? path,
    String? range,
    Stream<List<int>>? stream,
    int? length,
    bool head = false,
    Map<String, String>? headers,
  }) => super.request(
    key,
    op,
    data: data,
    path: path,
    range: range,
    stream: op == 'upload' && delayPut ? _throttle(stream!) : stream,
    length: length,
    head: head,
    headers: headers,
  );
}

class _Node {
  _Node(this.root);
  final Directory root;
  String? config;
  late _Endpoint desk;
  File file(String name) => File(p.join(root.path, name));
  Future<void> start() async {
    desk = _Endpoint((op, args) async {
      switch (op) {
        case 'info':
          return {
            'root': root.path,
            'name': p.basename(root.path),
            'platform': 'Android',
          };
        case 'load':
          return config;
        case 'save':
          config = args['data'];
          return null;
        case 'stats':
          return <String, dynamic>{};
        case 'usb':
          return <String>[];
        default:
          throw UnsupportedError(op);
      }
    });
    await desk.start();
  }

  Future<void> pair(_Node other) async {
    desk.notice(other.desk.hello, '127.0.0.1');
    await desk.pair(other.desk.id, other.desk.issuePin());
    await other.desk.call('autoReceive', {'device': desk.id, 'enabled': false});
    await other.desk.check(desk.id);
  }

  Future<List<Json>> records([String field = 'tasks']) async =>
      List<Json>.from((await desk.snapshot())[field]);
  Future<Json> task() async => (await records()).single;
  Future<void> accept() async {
    await _until(() async => (await records('offers')).isNotEmpty);
    await desk.call('answer', {
      'offer': (await records('offers')).single['offer'],
      'accept': true,
    });
  }

  Future<void> stop() async {
    if (!desk.release.isCompleted) desk.release.complete();
    await desk.stop();
  }
}

Future<void> _until(Future<bool> Function() check) async {
  final timer = Stopwatch()..start();
  while (!await check()) {
    if (timer.elapsed > const Duration(seconds: 15)) {
      fail('Transfer failed to settle');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

Future<void> _end(_Node node, {String expectState = 'complete'}) async {
  await _until(
    () async => ![
      'running',
      'reconnecting',
      'waiting',
    ].contains((await node.task())['state']),
  );
  final t = await node.task();
  expect(t['state'], expectState, reason: '$t');
}

void main() {
  late Directory sandbox;
  late _Node a, b, c;
  final payload = Uint8List.fromList(
    List<int>.generate(2 * 1024 * 1024, (i) => (i * 17 + i ~/ 5555) % 256),
  );
  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp(
      'syncdesk-resume-transfer-',
    );
    _Node node(String name) => _Node(Directory(p.join(sandbox.path, name)));
    a = node('pc');
    b = node('one');
    c = node('two');
    await Future.wait([a.start(), b.start(), c.start()]);
    await a.pair(b);
    await a.file('data.bin').writeAsBytes(payload);
  });
  tearDown(() async {
    await Future.wait([a.stop(), b.stop(), c.stop()]);
    final resolved = await sandbox.resolveSymbolicLinks();
    if (p.isWithin(
          await Directory.systemTemp.resolveSymbolicLinks(),
          resolved,
        ) &&
        p.basename(resolved).startsWith('syncdesk-resume-transfer-')) {
      await sandbox.delete(recursive: true);
    }
  });

  test(
    'one multicast target restarts at its saved offset while the other finishes',
    () async {
      await a.pair(c);
      a.desk.holdFor = b.desk.id;
      final batch = await a.desk.call('sendMany', {
        'devices': [b.desk.id, c.desk.id],
        'items': await a.desk.entries(a.desk.id, ''),
      });
      await Future.wait([b.accept(), c.accept()]);
      await _until(() async => (await b.task())['done'] == 512 * 1024);
      await b.desk.call('network', {'wired': true});
      expect((await b.task())['state'], 'reconnecting');
      expect(await b.file('data.bin').exists(), isFalse);
      final key = (await b.task())['key'];
      await b.stop();
      a.desk.release.complete();
      await _end(c);
      await _until(
        () async => (await a.records()).any((t) => t['state'] == 'complete'),
      );
      final tasks = await a.records();
      expect(tasks.map((e) => e['batch']).toSet(), {batch['batch']});
      expect(
        tasks.singleWhere((t) => t['to'] == c.desk.id)['state'],
        'complete',
      );
      expect(
        tasks.singleWhere((t) => t['to'] == b.desk.id)['done'],
        lessThan(payload.length),
      );
      await b.start();
      expect((await b.task())['key'], key);
      final scans = <int>[];
      var verification = Duration.zero;
      b.desk.share = Share(
        b.root,
        onResumeScan: (bytes, elapsed) {
          scans.add(bytes);
          verification += elapsed;
        },
      );
      final resume = Stopwatch()..start();
      await b.desk.call('network');
      a.desk.notice(b.desk.hello, '127.0.0.1');
      await _end(b);
      resume.stop();
      expect(scans, [512 * 1024]);
      stdout.writeln(
        'TLS download after restart, one ${scans.single}-byte scan '
        'in ${verification.inMicroseconds} us, '
        'from network switch to delivery ${resume.elapsedMilliseconds} ms',
      );
      await _until(
        () async => (await a.records()).every((t) => t['state'] == 'complete'),
      );
      expect((await b.task())['resumedAt'], 512 * 1024);
      expect(a.desk.ranges, contains('bytes=524288-'));
      expect(
        await fileSha256(b.file('data.bin').path),
        await fileSha256(c.file('data.bin').path),
      );
      expect(
        await fileSha256(b.file('data.bin').path),
        await fileSha256(a.file('data.bin').path),
      );
    },
  );

  test(
    'remote paste negotiates a positive upload offset after losing its adapter',
    () async {
      await b.desk.call('grant', {'device': a.desk.id, 'write': true});
      a.desk.delayPut = true;
      await a.desk.call('transfer', {
        ...(await a.desk.entries(a.desk.id, '')).single,
        'to': b.desk.id,
      });
      await _until(() async => (await a.task())['done'] >= 1024 * 1024);
      await _until(() async {
        final files = await b.root
            .list(recursive: true)
            .where((e) => e.path.endsWith('.part'))
            .toList();
        return files.isNotEmpty && await File(files.first.path).length() > 0;
      });
      await a.desk.call('network', {'wired': true});
      a.desk.release.complete();
      await _until(() async => (await a.task())['state'] == 'reconnecting');
      await a.desk.call('network');
      await _end(a);
      expect(b.desk.uploads.first, 0);
      expect(b.desk.uploads.last, greaterThan(0));
      expect((await a.task())['resumedAt'], b.desk.uploads.last);
      expect(
        await fileSha256(b.file('data.bin').path),
        await fileSha256(a.file('data.bin').path),
      );
    },
  );

  test('a changed source is never spliced into a partial file', () async {
    a.desk.holdFor = b.desk.id;
    await b.desk.call('transfer', {
      ...(await b.desk.entries(a.desk.id, '')).single,
      'device': a.desk.id,
    });
    await _until(() async => (await b.task())['done'] == 512 * 1024);
    await b.desk.setActive(false);
    a.desk.release.complete();
    await a.file('data.bin').writeAsBytes(payload.reversed.toList());
    await b.desk.setActive(true);
    await _end(b, expectState: 'error');
    expect(await b.file('data.bin').exists(), isFalse);
    expect((await b.task())['error'], contains('源文件已更改'));
  });

  test(
    'sender can cancel one recipient without cancelling the other offer',
    () async {
      await a.pair(c);
      await a.desk.call('sendMany', {
        'devices': [b.desk.id, c.desk.id],
        'items': await a.desk.entries(a.desk.id, ''),
      });
      await _until(
        () async =>
            (await b.records('offers')).isNotEmpty &&
            (await c.records('offers')).isNotEmpty,
      );
      final cancelled = (await a.records()).singleWhere(
        (e) => e['to'] == b.desk.id,
      );
      await a.desk.call('cancel', {'key': cancelled['key']});
      await _until(() async => (await b.records('offers')).isEmpty);
      await c.accept();
      await _end(c);
      expect(
        (await a.records()).singleWhere((t) => t['to'] == b.desk.id)['state'],
        'cancelled',
      );
    },
  );
}
