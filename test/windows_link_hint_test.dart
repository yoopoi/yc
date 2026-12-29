import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/engine/windows_link_hint.dart';

void main() {
  test('modified EUI-64 toggles the U/L bit and inserts ff:fe', () {
    expect(
      eui64LinkHint([0x00, 0x11, 0x22, 0x33, 0x44, 0x55]),
      'fe80::211:22ff:fe33:4455',
    );
    expect(
      eui64LinkHint([0x02, 0x11, 0x22, 0x33, 0x44, 0x55]),
      'fe80::11:22ff:fe33:4455',
    );
  });

  test('empty, redacted, multicast and invalid MACs yield no hint', () {
    for (final mac in const <List<int>>[
      [],
      [0, 0, 0, 0, 0, 0],
      [2, 0, 0, 0, 0, 0],
      [255, 255, 255, 255, 255, 255],
      [1, 0, 94, 1, 2, 3],
      [0, 1, 2, 3, 4],
      [0, 1, 2, 3, 4, 5, 6],
      [0, 1, 2, 3, 4, -1],
      [0, 1, 2, 3, 4, 256],
    ]) {
      expect(eui64LinkHint(mac), isNull);
    }
  });

  test('invalid endpoints do not require a neighbor query', () {
    for (final host in [
      '',
      'example.invalid',
      'fe80::1',
      '0.0.0.0',
      '127.0.0.1',
      '224.0.0.1',
      '240.0.0.1',
      '255.255.255.255',
    ]) {
      expect(windowsLinkHint(host, 1), isNull);
    }
    for (final index in [-1, 0, 0xffffffff, 0x100000000]) {
      expect(windowsLinkHint('192.168.1.5', index), isNull);
    }
    if (!Platform.isWindows) {
      expect(windowsLinkHint('192.168.1.5', 1), isNull);
    }
  });

  // Opt in only for a known paired address already in the local cache.
  const host = String.fromEnvironment('SYNC_HINT_IPV4');
  const index = int.fromEnvironment('SYNC_HINT_INDEX');
  const expected = String.fromEnvironment('SYNC_HINT_EXPECTED');
  if (Platform.isWindows &&
      host.isNotEmpty &&
      index > 0 &&
      expected.isNotEmpty) {
    test('reads one existing Windows neighbor cache entry', () {
      expect(windowsLinkHint(host, index), expected);
    });
  }
}
