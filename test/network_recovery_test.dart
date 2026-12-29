import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

const _ip = '127.0.0.1';

class _Host {
  _Host(this.root);
  final Directory root;
  String? saved;
  Completer<void>? saveGate;
  final saving = Completer<void>();
  bool reject = false;

  Future<dynamic> invoke(String op, Json args) async {
    switch (op) {
      case 'info':
        return {'platform': 'Android', 'name': '测试手机', 'root': root.path};
      case 'load':
        return saved;
      case 'save':
        final gate = saveGate;
        if (gate != null) {
          if (!saving.isCompleted) saving.complete();
          await gate.future;
        }
        if (reject) throw const FileSystemException('保存失败');
        saved = args['data'];
        return null;
      case 'usb':
        return [_ip];
      case 'stats':
        return <String, dynamic>{};
      default:
        throw UnsupportedError(op);
    }
  }
}

// Real HTTPS and UDP sockets use ephemeral ports on loopback only. A /32
// prevents broadcasts or discovery traffic to any physical network.
class _Node extends Desk {
  _Node(_Host host) : super(host.invoke, testing: true, port: 0);
  String card = 'Wi-Fi';
  int scans = 0, receivers = 0, senders = 0;
  int receiverFailures = 0, senderFailures = 0;
  RawDatagramSocket? receiver, sender;
  Completer<void>? bindingGate;
  final bindingStarted = Completer<void>();
  Completer<List<Json>>? inventory;

  @override
  bool get discoveryEnabled => true;

  @override
  Future<List<Json>> networkInterfaces() async {
    scans++;
    final pending = inventory;
    inventory = null;
    if (pending != null) return pending.future;
    return [
      {'name': card, 'ip': _ip, 'mask': '255.255.255.255'},
    ];
  }

  @override
  Future<RawDatagramSocket> bindDiscoverySocket(String? local) async {
    if (local == null) {
      receivers++;
      if (receiverFailures > 0) {
        receiverFailures--;
        throw const SocketException('receiver unavailable');
      }
      if (bindingGate != null) {
        if (!bindingStarted.isCompleted) bindingStarted.complete();
        await bindingGate!.future;
      }
      return receiver = await RawDatagramSocket.bind(_ip, 0);
    }
    senders++;
    if (senderFailures > 0) {
      senderFailures--;
      throw const SocketException('sender unavailable');
    }
    return sender = await RawDatagramSocket.bind(_ip, 0);
  }
}

Future<void> _until(bool Function() ready) async {
  final watch = Stopwatch()..start();
  while (!ready()) {
    if (watch.elapsed > const Duration(seconds: 5)) {
      fail('Network recovery timed out');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  late Directory temp;
  late _Host host;
  late _Node node;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('syncdesk-network-recovery-');
    host = _Host(Directory(p.join(temp.path, 'shared')));
    node = _Node(host);
    await node.start(activate: false);
  });

  tearDown(() async {
    for (final gate in [host.saveGate, node.bindingGate]) {
      if (gate != null && !gate.isCompleted) gate.complete();
    }
    host.reject = false;
    await node.stop();
    await temp.delete(recursive: true);
  });

  test('a closed HTTPS listener recovers on the same network', () async {
    await node.setActive(true);
    final first = node.server!;
    expect(node.hello['port'], first.port);
    await first.close(force: true);
    // Discovery may construct a hello between socket loss and the OS
    // connectivity callback. It must not query a closed HttpServer.
    expect(() => node.hello, returnsNormally);
    await _until(() => node.server != null && node.server != first);
    expect(node.hello['port'], node.server!.port);
    expect(node.hello['port'], isPositive);
    expect(node.active, isTrue);
  });

  test('UDP bind retries automatically without replacing HTTPS', () async {
    node.receiverFailures = 1;
    await node.setActive(true);
    final https = node.server;
    expect(https, isNotNull);
    expect(node.warning, contains('UDP'));
    expect(node.receivers, 1);
    await node.refresh(); // A periodic poll cannot bypass backoff.
    expect(node.receivers, 1);
    await _until(() => node.warning == null && node.sender != null);
    expect(node.receivers, 2);
    expect(node.server, same(https));
  });

  test(
    'manual refresh repairs only missing sockets, including runtime loss',
    () async {
      node.receiverFailures = 1;
      node.senderFailures = 1;
      await node.setActive(true);
      final https = node.server;
      await node.call('refresh');
      final receiver = node.receiver;
      expect(receiver, isNotNull);
      expect(node.warning, contains(_ip));
      await node.call('refresh');
      expect(node.warning, isNull);
      expect(node.receiver, same(receiver));
      expect(node.senders, 2);
      node.sender!.close();
      await _until(() => node.warning?.contains(_ip) == true);
      await node.call('refresh');
      expect(node.senders, 3);
      expect(node.receiver, same(receiver));
      receiver!.close();
      await _until(() => node.warning?.contains('UDP') == true);
      await node.call('refresh');
      expect(node.receiver, isNot(same(receiver)));
      expect(node.warning, isNull);
      expect(node.server, same(https));
    },
  );

  test(
    'a pending retry and callback cannot restart a background phone',
    () async {
      node.receiverFailures = 1;
      await node.setActive(true);
      node.networkChanged();
      await node.setActive(false);
      await node.setActive(false);
      node.networkChanged();
      await node.call('refresh');
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(node.scans, 1);
      expect(node.receivers, 1);
      expect(node.server, isNull);
      await node.setActive(true);
      expect(node.receivers, 2);
      expect(node.warning, isNull);
    },
  );

  test(
    'a late UDP bind result cannot take over a newer foreground session',
    () async {
      final gate = node.bindingGate = Completer<void>();
      final starting = node.setActive(true);
      await node.bindingStarted.future.timeout(const Duration(seconds: 4));
      await node.setActive(false);
      node.bindingGate = null;
      await node.setActive(true);
      final https = node.server;
      final activeSender = node.sender;
      gate.complete();
      await starting;
      await node.call('refresh');
      expect(node.receivers, 2);
      expect(node.senders, 1);
      expect(node.sender, same(activeSender));
      expect(node.server, same(https));
      expect(node.warning, isNull);
    },
  );

  test(
    'foreground events coalesce and a newer request rescans after an in-flight scan',
    () async {
      expect(node.active, isFalse);
      expect(node.server, isNull);
      node.networkChanged();
      await node.setActive(true);
      final original = node.server;
      node.card = 'USB';
      for (var i = 0; i < 8; i++) {
        node.networkChanged();
      }
      await _until(() => node.receivers == 2 && node.senders == 2);
      expect(node.scans, 2);
      expect(node.server, isNot(same(original)));
      await node.refresh();
      final before = node.scans;
      final pending = node.inventory = Completer<List<Json>>();
      final old = node.refresh();
      node.card = 'Ethernet';
      final fresh = node.call('refresh');
      pending.complete([
        {'name': 'USB', 'ip': _ip, 'mask': '255.255.255.255'},
      ]);
      await Future.wait([old, fresh]);
      expect(node.networks.single['name'], 'Ethernet');
      expect(node.scans, before + 2);
    },
  );

  test('a pause while saving the USB selection wins until resume', () async {
    await node.setActive(true);
    final gate = host.saveGate = Completer<void>();
    final changing = node.call('network', {'wired': true});
    await host.saving.future.timeout(const Duration(seconds: 4));
    expect(node.server, isNull);
    await node.setActive(false);
    gate.complete();
    await changing;
    expect(node.active, isFalse);
    expect(node.server, isNull);
    expect(node.usb, isTrue);
    expect(node.receivers, 1);
    await node.setActive(true);
    expect(node.server, isNotNull);
    expect(node.binding, _ip);
    expect(node.receivers, 2);
  });

  test('a transient scan failure clears on the same live network', () async {
    await node.setActive(true);
    final original = node.server;
    final pending = node.inventory = Completer<List<Json>>();
    final scan = node.refresh();
    pending.completeError(const SocketException('interfaces unavailable'));
    await scan;
    expect(node.warning, contains('刷新网络'));
    await node.call('refresh');
    expect(node.warning, isNull);
    expect(node.server, same(original));
    expect(node.receivers, 1);
  });

  test(
    'failed settings save restores the earlier binding and activity',
    () async {
      await node.setActive(true);
      await node.call('network', {'wired': true});
      final lastSaved = host.saved;
      host.reject = true;
      await expectLater(
        node.call('network'),
        throwsA(isA<FileSystemException>()),
      );
      expect(node.usb, isTrue);
      expect(node.binding, _ip);
      expect(node.server, isNotNull);
      expect(host.saved, lastSaved);
    },
  );

  test('overlapping changes use the last mode and latest visibility', () async {
    await node.setActive(true);
    final gate = host.saveGate = Completer<void>();
    final first = node.call('network', {'wired': true});
    await host.saving.future.timeout(const Duration(seconds: 4));
    final second = node.call('network', {'adapter': 'Wi-Fi'});
    await node.setActive(false);
    await node.setActive(true);
    expect(node.server, isNull);
    gate.complete();
    await Future.wait([first, second]);
    expect(node.usb, isFalse);
    expect(node.adapter, 'Wi-Fi');
    expect(jsonDecode(host.saved!)['adapter'], 'Wi-Fi');
    expect(node.binding, _ip);
    expect(node.receivers, 2);
  });
}
