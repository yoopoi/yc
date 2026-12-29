import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/mesh.dart';
import 'package:sync_everything/engine/storage.dart';

const _loopback = '127.0.0.1';
const _usb = {'ip': _loopback, 'name': 'USB', 'mask': '255.255.255.0'};
const _wifi = {'ip': '127.0.0.2', 'name': 'Wi-Fi', 'mask': '255.255.255.0'};
const _cable = {'ip': '127.0.0.9', 'name': 'rndis0', 'mask': '255.255.255.252'};
const _remoteCable = '127.0.0.10';

// Only the native interface inventory and selected faults are simulated.
// All listeners, TLS identities, peer checks, upgrades and requests are real.
class _Node extends Desk {
  _Node(super.native) : super(testing: true, port: 0);
  final blocked = <String>{};
  List<Json> cards = [_usb, _wifi];
  Completer<List<Json>>? scanning;
  final parked = Completer<void>();
  final release = Completer<void>();
  String? holdFor;
  final ranges = <(bool, String?)>[];
  @override
  Future<List<Json>> networkInterfaces() async {
    final next = scanning;
    scanning = null;
    return next == null ? cards : next.future;
  }

  @override
  Future<void> servePeer(HttpRequest q, String key, bool writable) async {
    final r = q.response;
    if (q.connectionInfo?.localPort == server?.port && blocked.contains(key)) {
      r.statusCode = 503;
      reply(r, {'error': '直连链路中断'});
      return;
    }
    switch (q.uri.path) {
      case '/file':
        final direct = q.connectionInfo?.localPort == server?.port;
        ranges.add((direct, q.headers.value('range')));
        if (key == holdFor && direct) {
          holdFor = null;
          final file = File(
            await share.resolve(q.uri.queryParameters['path']!),
          );
          final size = await file.length();
          r.statusCode = 206;
          r.contentLength = size;
          r.headers.set(
            'x-sync-time',
            (await file.lastModified()).millisecondsSinceEpoch,
          );
          r.headers.set('content-range', 'bytes 0-${size - 1}/$size');
          await r.addStream(file.openRead(0, 512 * 1024));
          await r.flush();
          await release.future.timeout(
            const Duration(seconds: 15),
            onTimeout: () {},
          );
          return;
        }
        break;
      case '/park':
        parked.complete();
        await release.future;
        reply(r, {'old': true});
        return;
      case '/accept':
        final size = await q.fold<int>(0, (n, chunk) => n + chunk.length);
        reply(r, {'offset': q.headers.value('x-offset'), 'bytes': size});
        return;
    }
    await super.servePeer(q, key, writable);
  }
}

void main() {
  late Directory root;
  final nodes = <_Node>[];
  late _Node a, b, c;
  Future<_Node> node(String name) async {
    final result = _Node((op, args) async {
      switch (op) {
        case 'info':
          return {
            'name': name,
            'platform': name == 'B' ? 'Windows' : 'Android',
            'root': p.join(root.path, name),
          };
        case 'stats':
          return {'model': name};
        case 'load':
        case 'save':
          return null;
        case 'usb':
          return [_loopback, _cable['ip']!];
        default:
          throw UnsupportedError(op);
      }
    });
    nodes.add(result);
    await result.start();
    return result;
  }

  Future<void> pair(_Node x, _Node y) async {
    x.notice(y.hello, _loopback);
    await x.pair(y.id, y.issuePin(x.id));
    await Future.wait([x.check(y.id), y.check(x.id)]);
    expect(x.peers[y.id]?['online'], isTrue);
    expect(y.peers[x.id]?['online'], isTrue);
  }

  Future<void> connectHub(_Node hub) async {
    await pair(a, hub);
    await pair(hub, c);
    await hub.setRelay(true);
    await Future.wait([a.check(hub.id), c.check(hub.id)]);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('syncdesk-route-');
    a = await node('A');
    b = await node('B');
    c = await node('C');
    await pair(a, c);
  });

  tearDown(() async {
    for (final n in nodes) {
      if (!n.release.isCompleted) n.release.complete();
    }
    await Future.wait([for (final n in nodes) n.stop()]);
    nodes.clear();
    final resolved = await root.resolveSymbolicLinks();
    if (p.isWithin(
          await Directory.systemTemp.resolveSymbolicLinks(),
          resolved,
        ) &&
        p.basename(resolved).startsWith('syncdesk-route-')) {
      await root.delete(recursive: true);
    }
  });

  test(
    'a live direct transfer restarts at its saved byte over a relay without refresh or retry',
    () async {
      await connectHub(b);
      final file = File(p.join(c.share.root.path, 'interrupted.bin'));
      await file.writeAsBytes(
        List<int>.generate(
          2 * 1024 * 1024 + 79,
          (i) => (i * 37 + i ~/ 117) % 256,
        ),
      );
      c.holdFor = a.id;
      await a.call('transfer', {
        ...(await a.entries(c.id, '')).single,
        'device': c.id,
      });
      Future<Json> task() async => (await a.snapshot())['tasks'].single;
      Future<void> waitFor(bool Function(Json) predicate) async {
        final clock = Stopwatch()..start();
        while (!predicate(await task())) {
          if (clock.elapsed > const Duration(seconds: 13)) {
            fail('Transfer stalled ${await task()}, ranges ${c.ranges}');
          }
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      }

      await waitFor((t) => t['done'] == 512 * 1024);
      expect(c.ranges, [(true, 'bytes=0-')]);
      // No check(), refresh(), pause or manual resume from here on. The
      // heartbeat must evict the stalled socket and transfer its own retry.
      c.blocked.add(a.id);
      await waitFor((t) => t['state'] == 'complete' || t['state'] == 'error');
      c.release.complete();
      final result = await task();
      expect(result['state'], 'complete', reason: '$result');
      expect(result['resumedAt'], 512 * 1024);
      expect(c.ranges, [(true, 'bytes=0-'), (false, 'bytes=524288-')]);
      expect(a.peers[c.id]?['via'], b.id);
      final copy = File(p.join(a.share.root.path, 'interrupted.bin'));
      expect(await fileSha256(copy.path), await fileSha256(file.path));
      expect(await b.entries(b.id, ''), isEmpty);
    },
  );

  test(
    'automatic USB handoff is pinned, resumes twice and leaves other peers alone',
    () async {
      a.cards = [_wifi];
      await a.refresh();
      await a.check(c.id);
      await pair(a, b);
      final server = a.server;
      final unrelated = a.remote(b.id, 'park');
      unrelated.ignore(); // An early assertion failure may close this request.
      await b.parked.future.timeout(const Duration(seconds: 4));
      final file = File(p.join(c.share.root.path, 'handoff.bin'));
      const chunk = 512 * 1024;
      await file.writeAsBytes(
        List<int>.generate(chunk * 3 + 43, (i) => (i * 37 + i ~/ 117) % 256),
      );
      c.holdFor = a.id;
      await a.call('transfer', {
        ...(await a.entries(c.id, '')).single,
        'device': c.id,
      });
      Future<Json> task() async => (await a.snapshot())['tasks'].single;
      Future<void> until(bool Function(Json) predicate) async {
        final watch = Stopwatch()..start();
        while (!predicate(await task())) {
          if (watch.elapsed.inSeconds > 10) {
            fail('USB handoff stalled ${await task()}, ranges ${c.ranges}');
          }
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
      }

      await until((t) => t['done'] == chunk);
      a.cards = [_wifi, _cable];
      await a.refresh();
      final impostor = await HttpServer.bindSecure(_remoteCable, 0, b.tls);
      impostor.listen(
        (q) => fail('Unpinned peer received a request'),
        onError: (_) {},
      );
      try {
        a.notice({...c.hello, 'port': impostor.port}, _remoteCable);
        await a.check(c.id);
        expect(a.peers[c.id]?['host'], _loopback);
        expect((await task())['state'], 'running');
      } finally {
        await impostor.close(force: true);
      }

      final cable = await HttpServer.bindSecure(_remoteCable, 0, c.tls);
      final usbRanges = <String?>[];
      cable.listen((q) async {
        expect(q.connectionInfo?.remoteAddress.address, _cable['ip']);
        expect(q.headers.value('x-peer'), a.id);
        expect(
          q.headers.value('authorization'),
          'Bearer ${c.trusted[a.id]['token']}',
        );
        final r = q.response;
        try {
          if (q.uri.path != '/file') {
            await c.servePeer(q, a.id, false);
            return;
          }
          usbRanges.add(q.headers.value('range'));
          final size = await file.length();
          r.statusCode = 206;
          r.contentLength = size - chunk;
          r.headers.set(
            'x-sync-time',
            (await file.lastModified()).millisecondsSinceEpoch,
          );
          r.headers.set('content-range', 'bytes $chunk-${size - 1}/$size');
          await r.addStream(file.openRead(chunk, chunk * 2));
          await r.flush();
          await c.release.future;
        } finally {
          await r.close().catchError((_) {});
        }
      }, onError: (_) {});
      try {
        a.notice({...c.hello, 'port': cable.port}, _remoteCable);
        await until((t) => t['done'] == chunk * 2);
        expect(a.peers[c.id]?['host'], _remoteCable);
        expect(a.usesUsb(a.peers[c.id]!), isTrue);
        expect(usbRanges, ['bytes=524288-']);
        a.notice(c.hello, _loopback);
        await a.check(c.id);
        expect(a.peers[c.id]?['host'], _remoteCable);
        a.cards = [_wifi];
        await a.refresh();
        await until((t) => t['state'] == 'complete');
        expect(a.peers[c.id]?['host'], _loopback);
        expect(a.usesUsb(a.peers[c.id]!), isFalse);
        expect(a.server, same(server));
        expect(c.ranges, [(true, 'bytes=0-'), (true, 'bytes=1048576-')]);
        final copy = File(p.join(a.share.root.path, 'handoff.bin'));
        expect(await fileSha256(copy.path), await fileSha256(file.path));
        b.release.complete();
        expect(await unrelated, {'old': true});
      } finally {
        c.release.complete();
        await cable.close(force: true);
      }
    },
  );

  test(
    'switching Wi-Fi to USB waits for the adapter and resumes from the verified range',
    () async {
      a.cards = [_wifi];
      await a.refresh();
      await a.check(c.id);
      final file = File(p.join(c.share.root.path, 'wired.bin'));
      await file.writeAsBytes(
        List<int>.generate(1024 * 1024 + 39, (i) => (i * 97 + i ~/ 117) % 256),
      );
      c.holdFor = a.id;
      await a.call('transfer', {
        ...(await a.entries(c.id, '')).single,
        'device': c.id,
      });
      Future<Json> task() async => (await a.snapshot())['tasks'].single;
      final watch = Stopwatch()..start();
      while ((await task())['done'] != 524288) {
        if (watch.elapsed.inSeconds > 6) fail('No partial file on Wi-Fi');
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      await a.call('network', {'wired': true});
      expect(a.server, isNull);
      expect((await task())['state'], 'reconnecting');
      c.release.complete();
      // Only the native interface inventory changes. The discovery timer
      // must bind the new NIC, authenticate and resume without a manual call.
      a.cards = [_usb];
      while ((await task())['state'] != 'complete') {
        if (watch.elapsed.inSeconds > 17) {
          fail('USB recovery stalled ${await task()}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(a.binding, _loopback);
      expect(a.usb, isTrue);
      expect(c.ranges, [(true, 'bytes=0-'), (true, 'bytes=524288-')]);
      final copy = File(p.join(a.share.root.path, 'wired.bin'));
      expect(await fileSha256(copy.path), await fileSha256(file.path));
    },
  );

  test(
    'direct fails over in one check and only a pinned direct peer can replace a relay',
    () async {
      await connectHub(b);
      final token = a.trusted[c.id]['token'];
      final bytes = List<int>.generate(390123, (i) => i % 251);
      await File(p.join(c.share.root.path, 'data.bin')).writeAsBytes(bytes);
      c.blocked.add(a.id);
      await expectLater(a.entries(c.id, ''), throwsA(isA<HttpException>()));
      await a.check(c.id);
      expect(a.peers[c.id]?['online'], isTrue);
      expect(a.peers[c.id]?['via'], b.id);
      expect(a.peers[c.id]?['stats']['model'], 'C');
      expect((await a.entries(c.id, '')).single['name'], 'data.bin');

      // A stale route and an unrelated certificate cannot interrupt the stream.
      final stream = await a.request(c.id, 'file', path: 'data.bin');
      a.notice(c.hello, _loopback);
      await a.check(c.id);
      expect(a.peers[c.id]?['via'], b.id);
      a.notice({...c.hello, 'port': b.server!.port}, _loopback);
      await a.check(c.id);
      expect(a.peers[c.id]?['via'], b.id);
      c.blocked.clear();
      a.notice(c.hello, _loopback);
      await a.check(c.id);
      expect(a.peers[c.id]?['via'], isNull);
      expect(a.peers[c.id]?['port'], c.server!.port);
      expect(a.trusted[c.id]['token'], token);
      expect(await stream.expand((part) => part).toList(), bytes);
      await b.setActive(false);
      expect((await a.entries(c.id, '')).single['name'], 'data.bin');
    },
  );

  test(
    'prefers PC relay and moves to a second hub when the first opts out',
    () async {
      final d = await node('D');
      await connectHub(d);
      await connectHub(b);
      c.blocked.add(a.id);
      await Future.wait([a.check(c.id), a.check(c.id)]);
      expect(a.peers[c.id]?['via'], b.id);
      await b.setRelay(false);
      await a.check(b.id);
      await a.check(c.id);
      expect(a.peers[c.id]?['via'], d.id);
      expect(a.peers[c.id]?['online'], isTrue);
      expect(await a.entries(c.id, ''), isEmpty);
      await d.setRelay(false);
      await a.check(d.id);
      await a.check(c.id);
      expect(a.peers[c.id]?['online'], isFalse);
      expect(a.trusted.containsKey(c.id), isTrue);
    },
  );

  test(
    'same address with a changed interface aborts old requests, with no stale restart after USB selection',
    () async {
      final old = a.server;
      final pending = expectLater(
        a.remote(c.id, 'park'),
        throwsA(isA<HttpException>()),
      );
      await c.parked.future.timeout(const Duration(seconds: 2));
      a.cards = [
        _usb,
        {..._wifi, 'name': 'new-adapter'},
      ];
      await a.refresh();
      expect(a.server, isNot(same(old)));
      await pending.timeout(const Duration(seconds: 2));
      c.release.complete();
      await a.check(c.id);
      expect(a.peers[c.id]?['online'], isTrue);

      final stale = a.scanning = Completer<List<Json>>();
      final scanning = a.refresh();
      await a.call('network', {'wired': true});
      final current = a.server;
      expect(current, isNotNull);
      expect(a.binding, _loopback);
      stale.complete([]);
      await scanning;
      expect(a.server, same(current));
      expect(a.binding, _loopback);
      await a.check(c.id);
      expect(await a.entries(c.id, ''), isEmpty);
      a.cards = [_wifi];
      await a.refresh();
      expect(a.server, isNull);
      expect(a.peers[c.id]?['online'], isFalse);
      expect(a.warning, contains('USB'));
      await expectLater(a.entries(c.id, ''), throwsFormatException);
      a.cards = [_usb, _wifi];
      await a.refresh();
      await a.check(c.id);
      expect(a.binding, _loopback);
      expect(a.peers[c.id]?['online'], isTrue);
    },
  );

  test(
    'PUT forwards resume headers and stops a stalled producer immediately on USB loss',
    () async {
      await a.call('network', {'wired': true});
      await a.check(c.id);
      final res = await a.request(
        c.id,
        'accept',
        headers: {'x-offset': '131072'},
        length: 400000,
        stream: Stream.fromIterable([
          for (var i = 0; i < 10; i++) List<int>.filled(40000, i),
        ]),
      );
      expect(await body(res), {'offset': '131072', 'bytes': 400000});
      final started = Completer<void>(), cancelled = Completer<void>();
      final input = StreamController<List<int>>(
        onListen: started.complete,
        onCancel: cancelled.complete,
      );
      final upload = expectLater(
        a.request(c.id, 'accept', length: 1000000, stream: input.stream),
        throwsA(isA<HttpException>()),
      );
      input.add(List<int>.filled(300000, 88));
      await started.future.timeout(const Duration(seconds: 2));
      a.cards = [_wifi];
      await a.refresh();
      await Future.wait([
        upload,
        cancelled.future,
      ]).timeout(const Duration(seconds: 2));
      await input.close();
      expect(a.server, isNull);
      a.cards = [_usb];
      await a.refresh();
      await a.check(c.id);
      expect(await a.entries(c.id, ''), isEmpty);
    },
  );
}
