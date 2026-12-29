import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/storage.dart';

import 'drop_fixture.dart';

// Hold just the last message, after the recipient approves. All negotiation
// and file operations still run through the two real TLS endpoints.
class _Sender extends DropEndpoint {
  _Sender(super.native);
  Completer<void>? commitGate;
  final confirming = Completer<void>();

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
  }) async {
    if (op == 'pair-request' &&
        data?['action'] == 'commit' &&
        commitGate != null) {
      if (!confirming.isCompleted) confirming.complete();
      await commitGate!.future;
    }
    return super.request(
      key,
      op,
      data: data,
      path: path,
      range: range,
      stream: stream,
      length: length,
      head: head,
      headers: headers,
    );
  }
}

void main() {
  late Directory box;
  late DropNode pc, phone;
  late _Sender sender;

  setUp(() async {
    box = await Directory.systemTemp.createTemp('syncdesk-pair-request-');
    pc = DropNode(Directory(p.join(box.path, 'PC')), 'Windows');
    phone = DropNode(Directory(p.join(box.path, 'Phone')), 'Android');
    pc.desk = sender = _Sender(pc.native);
    await Future.wait([sender.start(), phone.start()]);
    pc.desk.notice(phone.desk.hello, '127.0.0.1');
  });
  tearDown(() async {
    await Future.wait([pc.desk.stop(), phone.desk.stop()]);
    final path = await box.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), path) &&
        p.basename(path).startsWith('syncdesk-pair-request-')) {
      await box.delete(recursive: true);
    }
  });

  Future<List<Json>> incoming() async =>
      List<Json>.from((await phone.desk.snapshot())['pairRequests']);
  Future<Json?> outgoing() async => (await pc.desk.snapshot())['pairOutgoing'];
  Future<Json> request() async {
    final result = await pc.desk.call('pairRequest', {'device': phone.id});
    expect(result['code'], matches(RegExp(r'^\d{6}$')));
    expect(result['until'], greaterThan(DateTime.now().millisecondsSinceEpoch));
    await awaitDrop(
      () async =>
          (await incoming()).isNotEmpty ||
          (await outgoing())?['status'] != 'pending',
    );
    final pending = (await outgoing())!;
    expect(pending['status'], 'pending', reason: pending['error']);
    expect(pending['id'], phone.id);
    expect(pending['request'], result['request']);
    expect(pending['code'], result['code']);
    final offer = (await incoming()).single;
    expect(offer['id'], pc.id);
    expect(offer['name'], 'PC');
    expect(offer['platform'], 'Windows');
    expect(offer['request'], result['request']);
    expect(offer['code'], result['code']);
    expect(offer['until'], greaterThan(DateTime.now().millisecondsSinceEpoch));
    for (final view in [pending, result, offer]) {
      for (final key in ['secret', 'token', 'challenge', 'issuedToken']) {
        expect(view.containsKey(key), isFalse);
      }
    }
    return result;
  }

  Future<Json> answer(Json offer, bool accept) => phone.desk.call(
    'pairAnswer',
    {'device': pc.id, 'request': offer['request'], 'accept': accept},
  );

  Future<Json> cancel(Json offer) => pc.desk.call('pairCancel', {
    'device': phone.id,
    'request': offer['request'],
  });

  void noTrust() {
    expect(pc.desk.trusted, isEmpty);
    expect(phone.desk.trusted, isEmpty);
  }

  Future<void> noAccess() async {
    noTrust();
    for (final (a, b) in [(pc, phone), (phone, pc)]) {
      await expectLater(a.desk.entries(b.id, ''), throwsFormatException);
      await expectLater(
        a.desk.change(b.id, 'mkdir', 'private'),
        throwsFormatException,
      );
      expect(await b.dir('private').exists(), isFalse);
    }
  }

  test('one click and explicit approval pair both devices read-only', () async {
    await phone.file('notes.txt').writeAsString('hello');
    final offer = await request();
    await noAccess();
    sender.commitGate = Completer<void>();
    try {
      await answer(offer, true);
      await sender.confirming.future.timeout(const Duration(seconds: 5));
      await noAccess();
      await expectLater(answer(offer, true), throwsFormatException);
    } finally {
      sender.commitGate!.complete();
    }
    await awaitDrop(() async => (await outgoing())?['status'] == 'paired');
    expect(await incoming(), isEmpty);
    expect(pc.desk.trusted[phone.id]['write'], isFalse);
    expect(phone.desk.trusted[pc.id]['write'], isFalse);
    expect((await pc.desk.entries(phone.id, '')).single['name'], 'notes.txt');
    await expectLater(
      pc.desk.change(phone.id, 'trash', 'notes.txt'),
      throwsFormatException,
    );
    expect(await phone.file('notes.txt').readAsString(), 'hello');
    await cancel(offer);
    expect(await outgoing(), isNull);
    expect(phone.desk.trusted.containsKey(pc.id), isTrue);
  });

  test(
    'Windows remembers local grants only for the current invitation',
    () async {
      final offer = await request();
      final selection = {
        'device': phone.id,
        'request': offer['request'],
        'enabled': true,
      };
      await expectLater(
        pc.desk.call('terminalGrant', {...selection, 'request': randomKey()}),
        throwsFormatException,
      );
      await pc.desk.call('terminalGrant', selection);
      await answer(offer, true);
      await awaitDrop(() async => (await outgoing())?['status'] == 'paired');
      expect(pc.desk.trusted[phone.id]['terminal'], isTrue);
      expect(pc.desk.trusted[phone.id]['write'], isFalse);
      await pc.desk.call('autoReceive', {'device': phone.id, 'enabled': false});
      await pc.desk.stop();
      await pc.start();
      expect(pc.desk.trusted[phone.id]['terminal'], isTrue);
      expect(pc.desk.trusted[phone.id]['autoReceive'], isFalse);
      await pc.desk.call('terminalGrant', {
        'device': phone.id,
        'enabled': false,
      });
      await expectLater(
        pc.desk.call('terminalGrant', selection),
        throwsFormatException,
      );
      expect(pc.desk.trusted[phone.id]['terminal'], isFalse);
    },
  );

  test('phone cannot enable its own terminal access when accepting', () async {
    final offer = await request();
    await phone.desk.call('pairAnswer', {
      'device': pc.id,
      'request': offer['request'],
      'accept': true,
      'terminal': true,
    });
    await awaitDrop(() async => (await outgoing())?['status'] == 'paired');
    expect(pc.desk.trusted[phone.id]['terminal'], isNot(isTrue));
    await expectLater(
      phone.desk.call('terminalGrant', {'device': pc.id, 'enabled': true}),
      throwsFormatException,
    );
  });

  test(
    'decline, cancel and retry discard stale answers and cancellations',
    () async {
      final declined = await request();
      await answer(declined, false);
      await awaitDrop(() async => (await outgoing())?['status'] == 'declined');
      expect(await incoming(), isEmpty);
      await expectLater(answer(declined, true), throwsFormatException);
      noTrust();
      final cancelled = await request();
      expect(cancelled['request'], isNot(declined['request']));
      await cancel(cancelled);
      expect(await outgoing(), isNull);
      expect(await incoming(), isEmpty);
      final current = await request();
      expect(current['request'], isNot(cancelled['request']));
      await cancel(cancelled);
      await expectLater(answer(cancelled, true), throwsFormatException);
      await expectLater(
        phone.desk.call('pairAnswer', {
          'device': randomKey(),
          'request': current['request'],
          'accept': true,
        }),
        throwsFormatException,
      );
      await expectLater(
        phone.desk.call('pairAnswer', {
          'device': pc.id,
          'request': current['request'],
          'accept': 'yes',
        }),
        throwsFormatException,
      );
      final repeated = await pc.desk.call('pairRequest', {'device': phone.id});
      expect(repeated['request'], current['request']);
      expect((await incoming()).single['request'], current['request']);
      await noAccess();
      await answer(current, true);
      await awaitDrop(() async => (await outgoing())?['status'] == 'paired');
      expect(phone.desk.trusted[pc.id]['write'], isFalse);
    },
  );

  test(
    'leaving the foreground discards incoming requests and stale approvals',
    () async {
      final offer = await request();
      await phone.desk.setActive(false);
      expect(await incoming(), isEmpty);
      await expectLater(answer(offer, true), throwsFormatException);
      await phone.desk.setActive(true);
      await expectLater(answer(offer, true), throwsFormatException);
      await awaitDrop(() async => (await outgoing())?['status'] != 'pending');
      expect((await outgoing())?['status'], anyOf('error', 'expired'));
      noTrust();
    },
  );

  test('a sender that goes offline stops refreshing its request', () async {
    final offer = await request();
    await pc.desk.setActive(false);
    expect((await outgoing())?['status'], 'error');
    // The live-request lease is shorter than the two-minute user deadline.
    await Future<void>.delayed(const Duration(seconds: 13));
    await expectLater(answer(offer, true), throwsFormatException);
    expect(await incoming(), isEmpty);
    noTrust();
  });

  test(
    'legacy PIN remains usable and existing trust cannot be replaced',
    () async {
      final offer = await request();
      await cancel(offer);
      final pin = phone.desk.issuePin(pc.id);
      expect(pin, matches(RegExp(r'^\d{8}$')));
      await pc.desk.call('pair', {'device': phone.id, 'pin': pin});
      await phone.grant(pc);
      final token = phone.desk.trusted[pc.id]['token'];
      await expectLater(
        pc.desk.call('pairRequest', {'device': phone.id}),
        throwsFormatException,
      );
      await expectLater(answer(offer, true), throwsFormatException);
      await pc.desk.forget(phone.id);
      pc.desk.notice(phone.desk.hello, '127.0.0.1');
      await pc.desk.call('pairRequest', {'device': phone.id});
      await awaitDrop(() async => (await outgoing())?['status'] == 'error');
      expect(await incoming(), isEmpty);
      expect(phone.desk.trusted[pc.id]['token'], token);
      expect(phone.desk.trusted[pc.id]['write'], isTrue);
      expect(pc.desk.trusted, isEmpty);
    },
  );
}
