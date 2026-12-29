import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

class _Host {
  _Host(this.root);
  final Directory root;
  String? saved;
  int samples = 0, writes = 0;
  bool failSave = false;
  Future<dynamic> native(String op, Json args) async {
    switch (op) {
      case 'info':
        return {
          'name': p.basename(root.path),
          'platform': 'Android',
          'root': root.path,
        };
      case 'stats':
        return {'sample': ++samples};
      case 'load':
        return saved;
      case 'save':
        if (failSave) throw const FormatException('保存失败');
        writes++;
        saved = args['data'];
        return null;
      default:
        throw UnsupportedError(op);
    }
  }
}

// Observe the real scheduler without opening non-loopback interfaces or
// waiting for every idle period in the test suite.
class _Device extends Desk {
  _Device(_Host host) : super(host.native, testing: true, port: 0);
  final intervals = <Duration>[];
  int? translatedPort;
  @override
  Json get hello => {
    ...super.hello,
    if (translatedPort != null) 'port': translatedPort,
  };
  @override
  void updateCadence() {
    runZoned(
      super.updateCadence,
      zoneSpecification: ZoneSpecification(
        createPeriodicTimer: (self, parent, zone, duration, callback) {
          intervals.add(duration);
          return parent.createPeriodicTimer(zone, duration, callback);
        },
      ),
    );
  }
}

Future<void> _waitFor(FutureOr<bool> Function() ready) async {
  final watch = Stopwatch()..start();
  while (!await ready()) {
    if (watch.elapsed > const Duration(seconds: 5)) {
      fail('Timed out waiting for an active file request');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  late Directory workspace;
  late _Host host;
  late _Device device;
  const regular = Duration(seconds: 3), idle = Duration(seconds: 9);
  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('syncdesk-power-');
    host = _Host(Directory(p.join(workspace.path, 'A')));
    device = _Device(host);
    await device.start();
  });
  tearDown(() async {
    await device.stop();
    final target = await workspace.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), target) &&
        p.basename(target).startsWith('syncdesk-power-')) {
      await workspace.delete(recursive: true);
    }
  });

  test(
    'appearance is validated, persists independently of e-ink, and rolls back on save failure',
    () async {
      expect((await device.snapshot())['theme'], 'system');
      await device.call('display', {'theme': 'dark', 'powerSave': true});
      await device.call('display', {'eink': true});
      await device.stop();
      device = _Device(host);
      await device.start();
      expect(await device.call('display'), {
        'theme': 'dark',
        'eink': true,
        'powerSave': true,
      });
      await expectLater(
        device.call('display', {'theme': 'automatic', 'eink': false}),
        throwsFormatException,
      );
      expect((await device.snapshot())['eink'], isTrue);
      host.failSave = true;
      await expectLater(
        device.call('display', {'theme': 'light'}),
        throwsFormatException,
      );
      host.failSave = false;
      expect((await device.snapshot())['theme'], 'dark');
      await device.call('display', {'theme': 'light', 'eink': false});
      expect((await device.snapshot())['theme'], 'light');
      expect(device.savingPower, isTrue);
    },
  );

  test(
    'partial display changes are independent, persistent and validated',
    () async {
      final initial = await device.snapshot();
      expect(initial['powerSave'], false);
      expect(initial['eink'], false);
      expect(device.intervals.last, regular);
      final identity = device.id;
      final server = device.server;
      await device.call('display', {'powerSave': true});
      expect(device.intervals.last, idle);
      final writes = host.writes;
      await device.call('display', {'powerSave': true});
      expect(host.writes, writes);
      await device.call('display', {'eink': true});
      expect(jsonDecode(host.saved!)['powerSave'], true);
      expect(jsonDecode(host.saved!)['eink'], true);
      expect(device.server, same(server));
      await device.call('display', {'powerSave': false});
      expect(device.savingPower, true);
      await device.stop();
      device = _Device(host);
      await device.start();
      expect(device.id, identity);
      expect((await device.snapshot())['eink'], true);
      expect((await device.snapshot())['powerSave'], false);
      expect(device.intervals.last, idle);
      await expectLater(
        device.call('display', {'powerSave': true, 'eink': 0}),
        throwsFormatException,
      );
      expect(device.settings['powerSave'], false);
      host.failSave = true;
      await expectLater(
        device.call('display', {'eink': false}),
        throwsFormatException,
      );
      expect(device.settings['eink'], true);
      expect(device.intervals.last, idle);
      host.failSave = false;
      await device.call('display', {'eink': false});
      expect(device.intervals.last, regular);
    },
  );

  test(
    'stats and cache checks are throttled, explicit refresh and deletes stay immediate',
    () async {
      await device.call('display', {'eink': true});
      final file = File(p.join(host.root.path, 'example.txt'));
      await file.writeAsString('abc');
      device.saved['other/example.txt'] = {'path': 'example.txt', 'dir': false};
      await device.snapshot();
      await file.delete();
      await Future<void>.delayed(const Duration(seconds: 3));
      expect((await device.snapshot())['downloaded'], isNotEmpty);
      expect(host.samples, 1);
      await device.call('refresh');
      expect((await device.snapshot())['downloaded'], isEmpty);
      expect(host.samples, 2);
      await file.writeAsString('abc');
      device.saved['other/example.txt'] = {'path': 'example.txt', 'dir': false};
      await device.call('change', {'action': 'trash', 'path': 'example.txt'});
      expect(device.saved, isEmpty);
    },
  );

  test(
    'temporary pairing and inbound transfers wake the scheduler without interrupting sockets',
    () async {
      final other = _Device(_Host(Directory(p.join(workspace.path, 'B'))));
      await other.start();
      addTearDown(other.stop);
      await device.call('display', {'powerSave': true});
      expect(device.intervals.last, idle);
      await device.call('pin', {'expected': other.id});
      expect(device.intervals.last, regular);
      await device.call('endPin');
      expect(device.intervals.last, idle);
      other.notice(device.hello, '127.0.0.1');
      await other.pair(device.id, device.issuePin(other.id));
      await device.call('grant', {'device': other.id, 'write': true});
      device.updateCadence();
      expect(device.intervals.last, idle);
      final server = device.server;
      final stream = StreamController<List<int>>();
      final chunk = Uint8List(256 * 1024);
      final incoming = other.request(
        device.id,
        'file',
        path: 'example.bin',
        stream: stream.stream,
        length: chunk.length * 2,
      );
      stream.add(chunk);
      try {
        await _waitFor(() => device.busyTransferring);
        expect(device.intervals.last, regular);
        await device.call('display', {'powerSave': false, 'eink': true});
        expect(device.server, same(server));
        expect(device.intervals.last, regular);
      } finally {
        stream.add(chunk);
        await stream.close();
      }
      await (await incoming).drain<void>();
      await _waitFor(() => !device.busyTransferring);
      expect(
        await File(p.join(host.root.path, 'example.bin')).length(),
        chunk.length * 2,
      );
      device.updateCadence();
      expect(device.intervals.last, idle);
    },
  );

  test(
    'a reverse session keeps its regular heartbeat in either power mode',
    () async {
      final guest = _Device(_Host(Directory(p.join(workspace.path, 'guest'))));
      await guest.start();
      addTearDown(guest.stop);
      await device.call('display', {'powerSave': true});
      await guest.call('display', {'eink': true});
      guest.translatedPort = device.server!.port;
      guest.notice(device.hello, '127.0.0.1');
      await guest.pair(device.id, device.issuePin(guest.id));
      await _waitFor(() async {
        await guest.check(device.id);
        final peer = device.peers[guest.id];
        return peer?['reverse'] == true && peer?['online'] == true;
      });
      guest.updateCadence();
      device.updateCadence();
      expect(device.intervals.last, regular);
      expect(guest.intervals.last, regular);
      expect(await device.entries(guest.id, ''), isEmpty);
    },
  );
}
