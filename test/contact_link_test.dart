import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/engine/mesh.dart';
import 'package:sync_everything/engine/storage.dart';

class _Endpoint extends Mesh {
  _Endpoint(super.native) : super(testing: true, port: 0);
  final removed = <(String, bool)>[];
  bool failCleanup = false;

  @override
  Future<void> onContactRemoved(String key, {required bool eraseChat}) async {
    expect(trusted.containsKey(key), isFalse);
    if (failCleanup) throw const FileSystemException('模拟清理中断');
    removed.add((key, eraseChat));
  }

  @override
  Future<void> servePeer(HttpRequest request, String key, bool writable) async {
    if (request.uri.path != '/status') throw const FormatException('未知操作');
    reply(request.response, {'name': name});
  }

  Json get pending => settings['contactRemovals'];
}

class _Node {
  _Node(this.name);
  final String name;
  String? saved;
  late _Endpoint engine;
  String get id => engine.id;

  Future<void> start() async {
    engine = _Endpoint((op, args) async {
      if (op == 'load') return saved;
      if (op == 'save') {
        saved = args['data'];
        return null;
      }
      throw UnsupportedError(op);
    });
    await engine.initNetwork({'platform': 'Windows', 'name': name});
    await engine.setActive(true);
  }

  Future<void> restart() async {
    final original = id;
    await engine.setActive(false);
    await start();
    expect(id, original);
  }

  void notice(_Node other) => engine.notice(other.engine.hello, '127.0.0.1');

  Future<void> pair(_Node other) async {
    notice(other);
    await engine.pair(other.id, other.engine.issuePin(id));
    await Future.wait([engine.check(other.id), other.engine.check(id)]);
  }

  // Pinned loopback HTTPS. This bypasses only the local API's validation so
  // the network endpoint can be exercised with stale or tampered messages.
  Future<(int, Json)> send(
    String from,
    String op, {
    Json? data,
    String? bearer,
  }) async {
    final client = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..findProxy = ((_) => 'DIRECT')
      ..badCertificateCallback = (cert, _, _) => fingerprint(cert.der) == id;
    try {
      final url = endpoint('127.0.0.1', engine.server!.port, op);
      final request = await client.openUrl(data == null ? 'GET' : 'POST', url);
      request.headers.set('x-peer', from);
      if (bearer != null) {
        request.headers.set('authorization', 'Bearer $bearer');
      }
      if (data != null) request.add(utf8.encode(jsonEncode(data)));
      final response = await request.close();
      return (response.statusCode, await body(response));
    } finally {
      client.close(force: true);
    }
  }
}

Future<void> _until(bool Function() done) async {
  final timer = Stopwatch()..start();
  while (!done()) {
    if (timer.elapsed > const Duration(seconds: 10)) fail('解除配对超时');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  late _Node a, b;
  setUp(() async {
    a = _Node('A');
    b = _Node('B');
    await Future.wait([a.start(), b.start()]);
    await a.pair(b);
  });
  tearDown(() async {
    await Future.wait([a.engine.setActive(false), b.engine.setActive(false)]);
  });

  test(
    'revokes both directions immediately and erases only matching contacts',
    () async {
      final old = a.engine.trusted[b.id]['token'] as String;
      final removal = a.engine.removeContact(b.id, eraseChat: true);
      expect(a.engine.trusted, isEmpty);
      expect(a.engine.peers, isEmpty);
      await removal;
      await _until(
        () => a.engine.pending.isEmpty && b.engine.removed.isNotEmpty,
      );
      expect(a.engine.removed, [(b.id, true)]);
      expect(b.engine.removed, [(a.id, true)]);
      expect(b.engine.trusted, isEmpty);
      expect(b.engine.peers, isEmpty);
      expect(a.saved, isNot(contains(old)));
      expect(b.saved, isNot(contains(old)));
      expect((await a.send(b.id, 'status', bearer: old)).$1, 403);
      expect((await b.send(a.id, 'status', bearer: old)).$1, 403);
      await expectLater(
        a.engine.removeContact(b.id, eraseChat: true),
        throwsFormatException,
      );
    },
  );

  test(
    'a queued proof survives two restarts and follows new discovery routes',
    () async {
      final original = a.engine.trusted[b.id]['token'] as String;
      await b.engine.setActive(false);
      await a.engine.setActive(false);
      await a.engine.removeContact(b.id, eraseChat: true);
      expect(a.saved, isNot(contains(original)));
      expect((a.engine.pending[b.id] as Json).keys.toSet(), {
        'proof',
        'eraseChat',
      });
      await a.restart();
      await b.restart();
      expect(a.engine.peers, isEmpty);
      expect(a.engine.trusted, isEmpty);
      expect(b.engine.trusted.containsKey(a.id), isTrue);
      final other = _Node('Other');
      await other.start();
      addTearDown(() => other.engine.setActive(false));
      a.engine.notice({
        ...b.engine.hello,
        'port': other.engine.server!.port,
      }, '127.0.0.1');
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(a.engine.pending.containsKey(b.id), isTrue);
      expect(other.engine.removed, isEmpty);
      a.notice(b);
      await _until(
        () => b.engine.removed.isNotEmpty && a.engine.pending.isEmpty,
      );
      expect(b.engine.removed, [(a.id, true)]);
      await a.restart();
      await b.restart();
      expect(a.engine.trusted, isEmpty);
      expect(b.engine.trusted, isEmpty);
      expect(a.engine.pending, isEmpty);
      expect(b.engine.removed, isEmpty);
    },
  );

  test(
    'only the former peer can pick up a notification on a one-way heartbeat',
    () async {
      await a.engine.setActive(false);
      await a.engine.removeContact(b.id, eraseChat: false);
      await a.restart();
      final proof = a.engine.pending[b.id]['proof'];
      for (final bearer in [randomKey(), proof]) {
        final result = await a.send(b.id, 'status', bearer: bearer);
        expect(result.$1, 403);
        expect(result.$2.containsKey('contactRemoval'), isFalse);
      }
      expect(
        (await a.send(
          b.id,
          'contact-remove-ack',
          data: {'proof': randomKey()},
        )).$1,
        403,
      );
      expect(a.engine.pending, isNotEmpty);
      b.notice(a);
      await _until(
        () => b.engine.removed.isNotEmpty && a.engine.pending.isEmpty,
      );
      expect(b.engine.removed, [(a.id, false)]);
      expect(b.engine.trusted, isEmpty);
      expect(a.engine.peers, isEmpty);
    },
  );

  test(
    'the proof binds both IDs, the erase choice and this exact pairing',
    () async {
      final c = _Node('C');
      await c.start();
      addTearDown(() => c.engine.setActive(false));
      await b.pair(c);
      await a.engine.setActive(false);
      await a.engine.removeContact(b.id, eraseChat: false);
      final notice = Json.from(a.engine.pending[b.id]);
      final thirdToken = b.engine.trusted[c.id]['token'];
      expect((await b.send(c.id, 'contact-remove', data: notice)).$1, 403);
      expect(
        (await b.send(
          a.id,
          'contact-remove',
          data: {...notice, 'eraseChat': true},
        )).$1,
        403,
      );
      expect(
        (await b.send(
          a.id,
          'contact-remove',
          data: {...notice, 'proof': randomKey()},
        )).$1,
        403,
      );
      expect((await b.send(a.id, 'status', bearer: notice['proof'])).$1, 403);
      expect(b.engine.removed, isEmpty);
      expect(b.engine.trusted.keys.toSet(), {a.id, c.id});
      expect(
        (await b.send(
          a.id,
          'contact-remove',
          data: {...notice, 'device': c.id, 'peer': c.id},
        )).$1,
        200,
      );
      expect(b.engine.removed, [(a.id, false)]);
      expect(b.engine.trusted[c.id]['token'], thirdToken);
      expect((await b.send(a.id, 'contact-remove', data: notice)).$1, 403);
      expect(b.engine.removed, hasLength(1));
    },
  );

  test(
    'an old removal and an old receipt never affect the next pairing',
    () async {
      await a.engine.setActive(false);
      await a.engine.removeContact(b.id, eraseChat: true);
      final old = Json.from(a.engine.pending[b.id]);
      await b.engine.forget(a.id);
      expect(b.engine.removed, isEmpty);
      expect(b.engine.pending, isEmpty);
      await a.restart();
      await b.pair(a);
      expect(a.engine.pending, isEmpty);
      final token = a.engine.trusted[b.id]['token'];
      expect((await b.send(a.id, 'contact-remove', data: old)).$1, 403);
      expect(b.engine.trusted[a.id]['token'], token);
      expect(b.engine.removed, isEmpty);
      await b.engine.setActive(false);
      await a.engine.removeContact(b.id, eraseChat: true);
      final current = a.engine.pending[b.id]['proof'];
      expect(current, isNot(old['proof']));
      expect((await a.send(b.id, 'contact-remove-ack', data: old)).$1, 403);
      expect(a.engine.pending[b.id]['proof'], current);
    },
  );

  test(
    'interrupted cleanup resumes before accepting new connections',
    () async {
      await a.engine.setActive(false);
      a.engine.failCleanup = true;
      await expectLater(
        a.engine.removeContact(b.id, eraseChat: true),
        throwsA(isA<FileSystemException>()),
      );
      expect(a.engine.trusted, isEmpty);
      await a.restart();
      expect(a.engine.removed, [(b.id, true)]);
      expect(a.engine.trusted, isEmpty);
      expect(a.engine.pending.containsKey(b.id), isTrue);
      await a.restart();
      expect(a.engine.removed, isEmpty);
    },
  );
}
