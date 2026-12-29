import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/engine/mesh.dart';
import 'package:sync_everything/engine/storage.dart';

const _ip = '127.0.0.1', _otherIp = '127.0.0.2';
final _pc = _hello('Windows', 'a'), _phone = _hello('Android', 'b');

Json _hello(String platform, String digit) => {
  'id': digit * 64,
  'name': '$platform 设备',
  'platform': platform,
  'port': servicePort,
};

Future<RawDatagramSocket> _bind([String ip = _ip]) async {
  final socket = await RawDatagramSocket.bind(ip, 0);
  addTearDown(socket.close);
  return socket;
}

LanDiscovery _start(
  Json self,
  RawDatagramSocket receiver,
  List<RawDatagramSocket> senders,
  int targetPort,
  List<(String, String)> found, {
  Map<String, String> linkAddresses = const {},
  void Function(Json, String, String)? onReturnPath,
  bool Function(String)? needsLink,
}) {
  final discovery = LanDiscovery(
    receiver: receiver,
    senders: {for (final s in senders) s.address.address: s},
    // A /32 makes the directed broadcast go to the loopback test endpoint.
    networks: [
      for (final s in senders)
        {'ip': s.address.address, 'mask': '255.255.255.255'},
    ],
    targetPort: targetPort,
    hello: () => self,
    allowAddress: (ip) => ip == _ip || ip == _otherIp,
    onPeer: (peer, ip) => found.add((peer['id'] as String, ip)),
    linkAddresses: linkAddresses,
    onReturnPath: onReturnPath,
    needsLink: needsLink,
  );
  addTearDown(discovery.close);
  return discovery;
}

List<Datagram> _listen(RawDatagramSocket socket) {
  final received = <Datagram>[];
  socket.listen((event) {
    if (event != RawSocketEvent.read) return;
    while (true) {
      final message = socket.receive();
      if (message == null) break;
      received.add(message);
    }
  });
  return received;
}

Future<void> _send(
  RawDatagramSocket from,
  RawDatagramSocket to,
  Json message,
) async {
  final payload = utf8.encode(jsonEncode({'syncdesk': 1, ...message}));
  // A nonblocking UDP socket can briefly have no write slot on Windows.
  // Retry only zero-byte writes, never a datagram already queued for delivery.
  await _until(() {
    final written = from.send(payload, to.address, to.port);
    if (written == 0) return false;
    expect(written, payload.length);
    return true;
  });
}

Json _decode(Datagram packet) => jsonDecode(utf8.decode(packet.data)) as Json;

Future<void> _until(bool Function() condition) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > const Duration(seconds: 3)) {
      fail('Timed out waiting for a loopback discovery packet');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 180));

// The IPv6 fallback deliberately leaves time for the normal UDP reply.
Future<void> _waitForFallback() =>
    Future<void>.delayed(const Duration(milliseconds: 700));

void main() {
  test('platform validation matches on UDP and pairing routes', () async {
    final receiver = await _bind(), sender = await _bind();
    final found = <(String, String)>[];
    _start(_pc, receiver, [], receiver.port, found);
    await _send(sender, receiver, _hello('unknown', 'e'));
    final allowed = [
      _hello('macOS', 'b'),
      _hello('iOS', 'c'),
      _hello('Linux', 'd'),
    ];
    for (final message in allowed) {
      await _send(sender, receiver, message);
    }
    await _until(() => found.length >= allowed.length);
    expect(
      found.map((row) => row.$1),
      unorderedEquals(allowed.map((m) => m['id'])),
    );
  });

  test(
    'IPv6 multicast selects a real interface on a wildcard socket',
    () async {
      await expectLater(LanDiscovery.bindLinkSender(0), throwsArgumentError);
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv6,
        includeLoopback: true,
      );
      final loopback = interfaces
          .where((nic) => nic.addresses.any((address) => address.isLoopback))
          .firstOrNull;
      if (loopback == null) {
        markTestSkipped('Host has no IPv6 loopback interface');
        return;
      }
      final sender = await LanDiscovery.bindLinkSender(loopback.index);
      addTearDown(sender.close);
      expect(sender.address, InternetAddress.anyIPv6);
      final value = sender.getRawOption(
        RawSocketOption.fromInt(
          RawSocketOption.levelIPv6,
          RawSocketOption.IPv6MulticastInterface,
          0,
        ),
      );
      expect(
        ByteData.sublistView(value).getUint32(0, Endian.host),
        loopback.index,
      );
    },
  );

  group('IPv6 multicast return challenges', () {
    const links = {
      _ip: 'fe80::1%4',
      _otherIp: 'fe80::2%7',
      '127.0.0.3': 'fe80::3%8',
    };
    // Include an unbound address and a stale zone alongside two live links.
    const joined = {4: _ip, 7: _otherIp, 9: '127.0.0.4', 10: '127.0.0.3'};
    final ask = randomKey();
    final message = {'syncdesk': 1, ..._phone, 'link6': 'fe80::a', 'ask': ask};
    List<(Json, String, String)> probes(
      String source, {
      Json? data,
      Uint8List? payload,
      bool Function(String)? allow,
    }) => LanDiscovery.linkProbes(
      Datagram(
        payload ?? utf8.encode(jsonEncode(data ?? message)),
        InternetAddress(source),
        51236,
      ),
      self: _pc['id'],
      joined: joined,
      linkAddresses: links,
      allowAddress: allow ?? (_) => true,
    ).toList();

    test('missing scope checks each live joined interface independently', () {
      final result = probes('fe80::a');
      expect(result.map((r) => (r.$2, r.$3)), [
        ('fe80::a%4', _ip),
        ('fe80::a%7', _otherIp),
      ]);
      for (final (data, _, _) in result) {
        expect(data, message);
      }
      final allowed = probes('fe80::a', allow: (host) => host.endsWith('%7'));
      expect(allowed.single.$3, _otherIp);
    });

    test('macOS, Linux and iOS pass the same IPv6 multicast validation', () {
      for (final platform in ['macOS', 'Linux', 'iOS']) {
        final link = probes(
          'fe80::a%4',
          data: {...message, 'platform': platform},
        );
        expect(link.single.$1['platform'], platform);
      }
    });

    test('explicit source scope cannot fall back to a different NIC', () {
      final (data, host, local) = probes('fe80::a%7').single;
      expect(data['ask'], ask);
      expect(host, 'fe80::a%7');
      expect(local, _otherIp);
      expect(probes('fe80::a%8'), isEmpty);
      expect(
        probes('fe80::a%7', allow: (host) => host.endsWith('%4')),
        isEmpty,
      );
      expect(
        probes('fe80::1%4', data: {...message, 'link6': 'fe80::1'}),
        isEmpty,
      );
    });

    test('untrusted announcements cannot redirect or invent challenges', () {
      for (final change in [
        {'link6': 'fe80::b'},
        {'link6': 'fe80::a%4'},
        {'link6': null},
        {'syncdesk': 2},
        {'id': _pc['id']},
        {'id': 'invalid'},
        {'port': servicePort + 1},
        {'platform': 'other'},
        {'reply': ask},
        {'ask': null},
        {'ask': 'invalid'},
      ]) {
        expect(probes('fe80::a', data: {...message, ...change}), isEmpty);
      }
      for (final source in ['::1', '169.254.0.1', '2001:db8::2', 'fec0::a']) {
        expect(probes(source, data: {...message, 'link6': source}), isEmpty);
      }
      expect(probes('fe80::a', payload: Uint8List.fromList([255])), isEmpty);
      expect(probes('fe80::a', payload: utf8.encode('[]')), isEmpty);
      expect(
        probes('fe80::a', data: {...message, 'name': 'x' * 1024}),
        isEmpty,
      );
    });
  });

  test('only a link-local literal may acquire our local zone', () {
    expect(scopedLinkAddress('fe80:0:0:0:0:0:0:1', 19), 'fe80::1%19');
    expect(scopedLinkAddress('fe80::1', 0), isNull);
    for (final input in [
      null,
      42,
      '::1',
      'fc00::2',
      '2001:db8::1',
      'fe80::1%19',
      'fe80::1%25wlan0',
      '192.168.1.1',
      'ff02::1',
      '::ffff:127.0.0.1',
    ]) {
      expect(scopedLinkAddress(input, 4), isNull);
    }
    expect(endpoint('fe80::1%19', servicePort, 'hello').host, 'fe80::1');
  });

  test(
    'each broadcast binds its zone-free IPv6 hint and nonce to one NIC',
    () async {
      final rx = await _bind(), phone = await _bind();
      final requests = _listen(phone);
      final pc = _start(
        _pc,
        rx,
        [await _bind(), await _bind(_otherIp)],
        phone.port,
        [],
        linkAddresses: const {_ip: 'fe80::a%4', _otherIp: 'fe80::b%7'},
      );
      pc.broadcast();
      await _until(() => requests.isNotEmpty);
      final message = _decode(requests.first);
      expect(message['link6'], 'fe80::a');
      final nonce = message['ask'] as String;
      expect(pc.acceptsReturn(_ip, nonce), isTrue);
      expect(pc.acceptsReturn(_otherIp, nonce), isFalse);
      expect(pc.acceptsReturn(_ip, randomKey()), isFalse);
      expect(pc.acceptsReturn(_ip, null), isFalse);

      // A new broadcast can race the earlier delayed return.
      pc.broadcast();
      await _until(() => requests.length >= 2);
      final next = _decode(requests.last)['ask'] as String;
      expect(next, isNot(nonce));
      expect(pc.acceptsReturn(_ip, nonce), isTrue);
      expect(pc.acceptsReturn(_ip, next), isTrue);
      pc.close();
      expect(pc.acceptsReturn(_ip, nonce), isFalse);
      expect(pc.acceptsReturn(_ip, next), isFalse);
    },
  );

  test('one-way UDP schedules one return on the matching interface', () async {
    final rx = await _bind(), source = await _bind();
    final replies = _listen(source);
    final found = <(String, String)>[];
    final returns = <(Json, String, String)>[];
    _start(
      _phone,
      rx,
      [await _bind(), await _bind(_otherIp)],
      source.port,
      found,
      linkAddresses: const {_ip: 'fe80::b%wlan0', _otherIp: 'fe80::c%usb0'},
      onReturnPath: (peer, ip, local) => returns.add((peer, ip, local)),
    );
    final ask = randomKey();
    for (var i = 0; i < 3; i++) {
      await _send(source, rx, {..._pc, 'link6': 'fe80::a', 'ask': ask});
    }
    await _until(() => replies.isNotEmpty && returns.isNotEmpty);
    await _settle();
    expect(found, [(_pc['id'], _ip)]);
    expect(_decode(replies.single)['reply'], ask);
    final (peer, ip, local) = returns.single;
    expect(peer['id'], _pc['id']);
    expect(peer['ask'], ask);
    expect(peer['link6'], 'fe80::a');
    expect(ip, _ip);
    expect(local, _ip);
  });

  test('a confirmed UDP path suppresses the scheduled return', () async {
    final pcRx = await _bind(), phoneRx = await _bind();
    final seenByPc = <(String, String)>[], seenByPhone = <(String, String)>[];
    final returns = <String>[];
    final pc = _start(
      _pc,
      pcRx,
      [await _bind()],
      phoneRx.port,
      seenByPc,
      linkAddresses: const {_ip: 'fe80::a%4'},
      onReturnPath: (peer, ip, local) => returns.add('pc'),
    );
    final phone = _start(
      _phone,
      phoneRx,
      [await _bind()],
      pcRx.port,
      seenByPhone,
      linkAddresses: const {_ip: 'fe80::b%wlan0'},
      onReturnPath: (peer, ip, local) => returns.add('phone'),
    );
    pc.broadcast();
    phone.broadcast();
    await _until(() => seenByPc.isNotEmpty && seenByPhone.isNotEmpty);
    await _waitForFallback();
    expect(returns, isEmpty);
  });

  test(
    'a trusted peer with a broken HTTPS route still gets a link probe after UDP succeeded',
    () async {
      final a = await _bind(), b = await _bind();
      final links = <String>[];
      final pc = _start(
        _pc,
        a,
        [await _bind()],
        b.port,
        [],
        linkAddresses: const {_ip: 'fe80::a%4'},
        needsLink: (key) => key == _phone['id'],
        onReturnPath: (peer, ip, local) => links.add(peer['id']),
      );
      final phone = _start(
        _phone,
        b,
        [await _bind()],
        a.port,
        [],
        linkAddresses: const {_ip: 'fe80::b%19'},
      );
      pc.broadcast();
      phone.broadcast();
      await _until(() => links.isNotEmpty);
      expect(links, [_phone['id']]);
    },
  );

  test('closing discovery cancels a pending one-way return', () async {
    final rx = await _bind(), source = await _bind();
    final replies = _listen(source);
    final returns = <String>[];
    final phone = _start(
      _phone,
      rx,
      [await _bind()],
      source.port,
      [],
      linkAddresses: const {_ip: 'fe80::b%wlan0'},
      onReturnPath: (peer, ip, local) => returns.add(ip),
    );
    await _send(source, rx, {..._pc, 'link6': 'fe80::a', 'ask': randomKey()});
    await _until(() => replies.isNotEmpty);
    phone.close();
    await _waitForFallback();
    expect(returns, isEmpty);
  });

  test('one broadcast discovers both peers without a reply loop', () async {
    final pcRx = await _bind(), phoneRx = await _bind();
    final seenByPc = <(String, String)>[], seenByPhone = <(String, String)>[];
    final pc = _start(_pc, pcRx, [await _bind()], phoneRx.port, seenByPc);
    _start(_phone, phoneRx, [await _bind()], pcRx.port, seenByPhone);

    // Only PC advertises. Android must answer the ephemeral source port.
    pc.broadcast();
    await _until(() => seenByPc.isNotEmpty && seenByPhone.isNotEmpty);
    await _settle();
    expect(seenByPc, [(_phone['id'], _ip)]);
    expect(seenByPhone, [(_pc['id'], _ip)]);
  });

  test('a burst of duplicate requests gets one unicast reply', () async {
    final rx = await _bind(), source = await _bind(), fixed = await _bind();
    final replies = _listen(source), unsolicited = _listen(fixed);
    final found = <(String, String)>[];
    _start(_phone, rx, [await _bind()], fixed.port, found);
    final ask = randomKey();
    for (var i = 0; i < 4; i++) {
      await _send(source, rx, {..._pc, 'ask': ask});
    }
    await _until(() => replies.isNotEmpty);
    await _settle();
    expect(found, [(_pc['id'], _ip)]);
    expect(unsolicited, isEmpty);
    expect(replies.single.port, rx.port);
    final response = _decode(replies.single);
    expect(response['id'], _phone['id']);
    expect(response['reply'], ask);
    expect(response.containsKey('ask'), isFalse);
  });

  test('response must match the request, source port and adapter', () async {
    final rx = await _bind(),
        tx = await _bind(),
        second = await _bind(_otherIp);
    final phone = await _bind(), wrongPort = await _bind();
    final requests = _listen(phone);
    final found = <(String, String)>[];
    final pc = _start(_pc, rx, [tx, second], phone.port, found);
    pc.broadcast();
    await _until(() => requests.isNotEmpty);
    final request = requests.first;
    expect(request.port, tx.port);
    expect(_decode(request).containsKey('link6'), isFalse);
    final ask = _decode(request)['ask'] as String;
    expect(ask, matches(RegExp(r'^[a-f0-9]{64}$')));
    final reply = {..._phone, 'reply': ask};
    await _send(phone, tx, {...reply, 'reply': randomKey()});
    await _send(wrongPort, tx, reply);
    await _send(phone, second, reply);
    await _send(phone, rx, reply);
    await _settle();
    expect(found, isEmpty);

    await _send(phone, tx, reply);
    await _until(() => found.isNotEmpty);
    expect(found, [(_phone['id'], _ip)]);
  });

  test(
    'self and malformed announcements cannot consume the reply slot',
    () async {
      final rx = await _bind(), source = await _bind();
      final replies = _listen(source);
      final found = <(String, String)>[];
      _start(_phone, rx, [await _bind()], source.port, found);
      final ask = randomKey();
      await _send(source, rx, {..._phone, 'ask': ask});
      await _send(source, rx, {..._pc, 'ask': 'invalid'});
      await _send(source, rx, {..._pc, 'port': servicePort + 1, 'ask': ask});
      await _send(source, rx, {..._pc, 'reply': true});
      await _settle();
      expect(replies, isEmpty);
      expect(found, isEmpty);
      await _send(source, rx, {..._pc, 'ask': ask});
      await _until(() => replies.isNotEmpty);
      expect(_decode(replies.single)['reply'], ask);
      expect(found, [(_pc['id'], _ip)]);
    },
  );

  test('legacy broadcasts get a single reply on the discovery port', () async {
    final rx = await _bind(), source = await _bind(), fixed = await _bind();
    final ephemeral = _listen(source), replies = _listen(fixed);
    final found = <(String, String)>[];
    _start(_phone, rx, [await _bind()], fixed.port, found);
    await _send(source, rx, _pc);
    await _until(() => replies.isNotEmpty && found.isNotEmpty);
    expect(found, [(_pc['id'], _ip)]);
    expect(_decode(replies.single)['reply'], isTrue);
    expect(_decode(replies.single)['id'], _phone['id']);
    await _send(fixed, rx, {..._pc, 'reply': true});
    await _settle();
    expect(replies, hasLength(1));
    expect(ephemeral, isEmpty);
  });
}
