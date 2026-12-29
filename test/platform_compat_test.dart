import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/storage.dart';
import 'package:sync_everything/platforms.dart';

import 'drop_fixture.dart';

// An authenticated relay can still report an unsupported downstream device.
class _Relay extends DropEndpoint {
  _Relay(super.native);
  final unknown = randomKey();

  @override
  List<Json> shareRoutes(String key) {
    final routes = super.shareRoutes(key);
    return [
      ...routes,
      if (routes.isNotEmpty)
        {'id': unknown, 'name': 'Other', 'platform': 'other'},
    ];
  }
}

class _ChatHost extends DropNode {
  _ChatHost(Directory root) : super(root, 'macOS');
  List<String>? reported;
  final calls = <String>[];

  @override
  Future<dynamic> native(String op, Json args) async {
    if (op == 'info') {
      return {
        ...await super.native(op, args) as Json,
        'chatRoot': p.join(root.parent.path, 'Chats'),
        'chatFileActions': ?reported,
      };
    }
    if (op == 'claimDrop') calls.add(op);
    if (op == 'dragChatFiles' || op == 'revealChatFile') {
      calls.add(op);
      return true;
    }
    return super.native(op, args);
  }
}

// Use the ordinary approval flow, including the certificate proof and HTTPS
// polling. A newly recognized platform still has to complete each pairing.
Future<void> _approve(DropNode sender, DropNode receiver) async {
  sender.desk.notice(receiver.desk.hello, '127.0.0.1');
  final sent = await sender.desk.call('pairRequest', {'device': receiver.id});
  expect(sent['platform'], receiver.platform);
  late Json offer;
  await awaitDrop(() async {
    final inbox = (await receiver.desk.snapshot())['pairRequests'] as List;
    final request = inbox.where((r) => r['id'] == sender.id).firstOrNull;
    if (request == null) return false;
    offer = request;
    return true;
  });
  expect(offer['platform'], sender.platform);
  expect(offer['request'], sent['request']);
  expect(offer['code'], sent['code']);
  expect(receiver.desk.trusted.containsKey(sender.id), isFalse);
  await receiver.desk.call('pairAnswer', {
    'device': sender.id,
    'request': sent['request'],
    'accept': true,
  });
  await awaitDrop(() async {
    if (!sender.desk.trusted.containsKey(receiver.id)) return false;
    await Future.wait([
      sender.desk.check(receiver.id),
      receiver.desk.check(sender.id),
    ]);
    return sender.desk.peers[receiver.id]?['online'] == true &&
        receiver.desk.peers[sender.id]?['online'] == true;
  });
  for (final (local, remote) in [(sender, receiver), (receiver, sender)]) {
    final record = local.desk.trusted[remote.id];
    expect(record['peer']['platform'], remote.platform);
    expect(record['write'], isFalse);
    expect(record['terminal'] == true, isFalse);
    expect(local.desk.peers[remote.id]?['via'], isNull);
  }
}

void main() {
  late Directory box;
  final nodes = <DropNode>[];
  DropNode node(String platform) =>
      DropNode(Directory(p.join(box.path, platform)), platform);

  setUp(() async {
    box = await Directory.systemTemp.createTemp('syncdesk-platform-');
  });
  tearDown(() async {
    await Future.wait([for (final node in nodes) node.desk.stop()]);
    nodes.clear();
    final root = await box.resolveSymbolicLinks();
    if (p.isWithin(await Directory.systemTemp.resolveSymbolicLinks(), root) &&
        p.basename(root).startsWith('syncdesk-platform-')) {
      await box.delete(recursive: true);
    }
  });

  for (final platform in ['macOS', 'Linux', 'iOS']) {
    test(
      '$platform pairs directly and is visible via a Windows relay',
      () async {
        final peer = node(platform),
            pc = node('Windows'),
            phone = node('Android');
        nodes.addAll([peer, pc, phone]);
        final relay = _Relay(pc.native);
        pc.desk = relay;
        await Future.wait([peer.start(), relay.start(), phone.start()]);
        await Future.wait([_approve(peer, pc), _approve(phone, pc)]);
        expect(phone.desk.peers.containsKey(peer.id), isFalse);
        await relay.setRelay(true);
        await awaitDrop(() async {
          await phone.desk.check(pc.id);
          return phone.desk.peers[peer.id]?['via'] == pc.id;
        });
        expect(phone.desk.peers[peer.id]?['platform'], platform);
        expect(phone.desk.peers.containsKey(relay.unknown), isFalse);
        expect(phone.desk.trusted.containsKey(peer.id), isFalse);
        await expectLater(
          phone.desk.entries(peer.id, ''),
          throwsFormatException,
        );
        await _approve(phone, peer);
        expect(await phone.desk.entries(peer.id, ''), isEmpty);
      },
    );
  }

  test('unknown platforms cannot register or start an invitation', () async {
    final phone = node('Android'), pc = node('Windows');
    nodes.addAll([phone, pc]);
    await Future.wait([phone.start(), pc.start()]);
    phone.desk.notice(pc.desk.hello, '127.0.0.1');
    for (final value in [null, 'macos', 'Linux ', 'other', 1]) {
      final hello = {...phone.desk.hello, 'platform': value};
      pc.desk.notice(hello, '127.0.0.1');
      expect(pc.desk.peers.containsKey(phone.id), isFalse);
      await expectLater(
        phone.desk.remote(pc.id, 'pair-request', {
          ...hello,
          'action': 'begin',
          'code': '012345',
          'request': randomKey(),
          'secret': randomKey(),
        }),
        throwsFormatException,
      );
    }
    expect((await pc.desk.snapshot())['pairRequests'], isEmpty);
    expect(pc.desk.trusted, isEmpty);
  });

  test('only legacy Windows hosts default to all desktop actions', () {
    final names = ChatFileAction.values.map((action) => action.name).toList();
    expect(chatFileActions('Windows', null), ChatFileAction.values.toSet());
    for (final desktop in ['Windows', 'macOS', 'Linux']) {
      expect(chatFileActions(desktop, []), isEmpty);
      expect(chatFileActions(desktop, 'drop'), isEmpty);
      expect(chatFileActions(desktop, ['dragOut', 'unknown', 'dragOut']), {
        ChatFileAction.dragOut,
      });
    }
    for (final mobile in ['iOS', 'Android', 'other']) {
      expect(chatFileActions(mobile, names), isEmpty);
    }
    expect(chatFileActions('Linux', null), isEmpty);
  });

  test('only local capabilities enable chat attachment operations', () async {
    final host = _ChatHost(Directory(p.join(box.path, 'local')));
    nodes.add(host);
    await host.start();
    host.desk.notice({
      'id': randomKey(),
      'name': 'Other',
      'platform': 'Windows',
      'port': 12345,
      'chatFileActions': ['drop', 'dragOut', 'reveal'],
    }, '127.0.0.1');
    expect((await host.desk.snapshot())['chatFileActions'], isEmpty);
    final source = await host.file('note.txt').writeAsString('private');
    await host.desk.call('chatSend', {
      'device': host.id,
      'items': await host.desk.entries(host.id, ''),
    });
    final list = await host.desk.call('chatList', {'device': host.id});
    final id = list['messages'].single['id'];
    final drop = {'device': host.id, 'token': dropToken};
    final reveal = {'device': host.id, 'id': id};
    final drag = {
      'device': host.id,
      'ids': [id],
    };
    host.tokens[dropToken] = [source.path];
    await expectLater(host.desk.call('chatDrop', drop), throwsFormatException);
    await expectLater(
      host.desk.call('chatReveal', reveal),
      throwsFormatException,
    );
    await expectLater(
      host.desk.call('chatDragOut', drag),
      throwsFormatException,
    );
    expect(host.calls, isEmpty);
    expect(host.tokens.containsKey(dropToken), isTrue);

    await host.desk.stop();
    host.reported = ['drop', 'reveal', 'unknown'];
    await host.start();
    expect((await host.desk.snapshot())['chatFileActions'], ['drop', 'reveal']);
    expect((await host.desk.call('chatDrop', drop))['count'], 1);
    await host.desk.call('chatReveal', reveal);
    await expectLater(
      host.desk.call('chatDragOut', drag),
      throwsFormatException,
    );
    expect(host.calls, ['claimDrop', 'revealChatFile']);
  });
}
