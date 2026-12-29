import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/engine/mesh.dart';
import 'package:sync_everything/engine/storage.dart';

void main() {
  Json peer(String host) => {'host': host, 'port': servicePort};
  Json trusted(String host) => {'token': randomKey(), 'peer': peer(host)};

  test('IPv4 history follows direct trusted routes only', () {
    final record = trusted('192.168.10.2');
    expect(trustedIPv4(record), '192.168.10.2');
    record['lastIPv4'] = '192.168.10.2';
    record['peer'] = peer('fe80::abcd%4');
    expect(trustedIPv4(record), '192.168.10.2');
    record['peer'] = peer('192.168.10.3');
    expect(trustedIPv4(record), '192.168.10.3');
    record['peer']['via'] = randomKey();
    expect(trustedIPv4(record), '192.168.10.2');
    record.remove('lastIPv4');
    expect(trustedIPv4(record), isNull);
    record['lastIPv4'] = '8.8.8.8';
    expect(trustedIPv4(record), isNull);
    expect(trustedIPv4({'peer': peer('192.168.10.4')}), isNull);
  });

  test('cached link hints never leave their bound subnet and zone', () {
    const cards = [
      {'ip': '192.168.10.4', 'mask': '255.255.255.0'},
      {'ip': '192.168.10.5', 'mask': '255.255.255.0'},
      {'ip': '192.168.20.4', 'mask': '255.255.255.0'},
    ];
    const links = {'192.168.10.4': 'fe80::1%4', '192.168.20.4': 'fe80::2%7'};
    final calls = <(String, int)>[];
    List<String> candidates(String ip, [String? hint = 'fe80::abc']) =>
        cachedLinkCandidates(ip, cards, links, (target, index) {
          calls.add((target, index));
          return hint;
        }).toList();
    for (final ip in [
      '127.0.0.1',
      '192.168.10.0',
      '192.168.10.255',
      '192.168.10.4',
      '10.10.0.20',
      '::1',
    ]) {
      expect(candidates(ip), isEmpty);
    }
    expect(calls, isEmpty);
    expect(candidates('192.168.10.16'), ['fe80::abc%4']);
    expect(candidates('192.168.20.19'), ['fe80::abc%7']);
    expect(calls, [('192.168.10.16', 4), ('192.168.20.19', 7)]);
    for (final invalid in [
      null,
      'fe80::1',
      'fe80::3%7',
      'ff02::1',
      'fec0::1',
      '127.0.0.1',
    ]) {
      expect(candidates('192.168.10.16', invalid), isEmpty);
    }
  });

  test('a legacy trusted address is rebound to live local zones only', () {
    final record = trusted('fe80::ab%12');
    expect(trustedLinkCandidates(record, []), isEmpty);
    expect(trustedLinkCandidates(record, ['fe80::1%3']), ['fe80::ab%3']);
    expect(trustedLinkCandidates(record, ['fe80::1%3', 'fe80::2%12']), [
      'fe80::ab%12',
      'fe80::ab%3',
    ]);
    expect(
      trustedLinkCandidates(record, [
        'fe80::1',
        'fe80::1%0',
        'fe80::1%wlan0',
        '127.0.0.1%2',
        '::1%3',
      ]),
      isEmpty,
    );
  });

  test('saved IPv6 survives a later authenticated IPv4 or relay route', () {
    final link = directLinkAddress(peer('FE80::AB%10'));
    expect(link, 'fe80::ab');
    final record = trusted('192.168.1.9')..['lastLink6'] = link;
    expect(trustedLinkCandidates(record, ['fe80::2%8']), ['fe80::ab%8']);
    record['peer'] = {...peer('fe80::9%8'), 'via': randomKey()};
    expect(trustedLinkCandidates(record, ['fe80::2%8']), ['fe80::ab%8']);
    record.remove('lastLink6');
    expect(trustedLinkCandidates(record, ['fe80::2%8']), isEmpty);
  });

  test(
    'never reinterpret a relay, reverse path or unsafe address as direct',
    () {
      final valid = peer('fe80::ab%12');
      for (final entry in [
        {...valid, 'via': randomKey()},
        {...valid, 'reverse': true},
        {...valid, 'port': 80},
        peer('192.168.1.2'),
        peer('2001:db8::abcd'),
        peer('::1'),
      ]) {
        expect(directLinkAddress(entry), isNull);
      }
      const bound = ['fe80::1%3'];
      expect(trustedLinkCandidates({'peer': valid}, bound), isEmpty);
      expect(trustedLinkCandidates(trusted('fe80::1%8'), bound), isEmpty);
      for (final hint in ['fe80::9%21', '::1', 'ff02::1', 'example.com']) {
        final record = trusted('192.168.1.2')..['lastLink6'] = hint;
        expect(trustedLinkCandidates(record, bound), isEmpty);
      }
    },
  );
}
