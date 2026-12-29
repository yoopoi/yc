import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/engine/storage.dart';
import 'drop_fixture.dart';

void main() {
  late DropNode pc, phone;
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('syncdesk-pair-id-');
    pc = DropNode(Directory(p.join(root.path, 'pc')), 'Windows');
    phone = DropNode(Directory(p.join(root.path, 'phone')), 'Android');
    await Future.wait([pc.start(), phone.start()]);
    phone.desk.notice(pc.desk.hello, '127.0.0.1');
  });
  tearDown(() async {
    await Future.wait([pc.desk.stop(), phone.desk.stop()]);
    final resolved = await root.resolveSymbolicLinks();
    if (p.isWithin(
          await Directory.systemTemp.resolveSymbolicLinks(),
          resolved,
        ) &&
        p.basename(resolved).startsWith('syncdesk-pair-id-')) {
      await root.delete(recursive: true);
    }
  });

  test('a certificate mismatch cannot open a confirmation prompt', () async {
    final fields = {'request': randomKey(), 'secret': randomKey()};
    final challenge = await phone.desk.remote(pc.id, 'pair-request', {
      ...phone.desk.hello,
      ...fields,
      'code': '012345',
      'action': 'begin',
    });
    expect(challenge['challenge'], hasLength(64));
    expect((await pc.desk.snapshot())['pairRequests'], isEmpty);
    await expectLater(
      phone.desk.remote(pc.id, 'pair-request', {...fields, 'action': 'commit'}),
      throwsFormatException,
    );
    await expectLater(
      phone.desk.remote(pc.id, 'pair-request', {
        ...fields,
        'action': 'prove',
        'certificate': pc.desk.settings['cert'],
        'signature': '',
      }),
      throwsFormatException,
    );
    expect((await pc.desk.snapshot())['pairRequests'], isEmpty);
    expect(pc.desk.trusted, isEmpty);
  });

  test('no confirmation without a valid matching identity signature', () async {
    final original = phone.desk.settings['key'];
    phone.desk.settings['key'] = pc.desk.settings['key'];
    final outgoing = await phone.desk.call('pairRequest', {'device': pc.id});
    expect(outgoing.keys, isNot(contains('secret')));
    await awaitDrop(
      () async =>
          (await phone.desk.snapshot())['pairOutgoing']?['status'] == 'error',
    );
    phone.desk.settings['key'] = original;
    expect((await pc.desk.snapshot())['pairRequests'], isEmpty);
    expect(pc.desk.trusted, isEmpty);
    expect(phone.desk.trusted, isEmpty);
  });
}
