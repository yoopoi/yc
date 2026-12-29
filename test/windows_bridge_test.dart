import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/bridge/drop_stub.dart';
import 'package:sync_everything/bridge/windows.dart';
import 'package:sync_everything/bridge/windows_store.dart';

void main() {
  if (!Platform.isWindows) return;
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  test(
    'content selection and activation keep separate attachment boundaries',
    () async {
      final temp = await Directory.systemTemp.createTemp('syncdesk-content-');
      final profile = await Directory(p.join(temp.path, 'profile')).create();
      final original = await Directory(p.join(profile.path, 'Chats')).create();
      final choice = await Directory(p.join(temp.path, '备份 目录')).create();
      final next = Directory(p.join(choice.path, 'Chats'));
      final bridge = WindowsBridge(store: WindowsStore(directory: profile));
      const channel = MethodChannel('syncdesk/native');
      addTearDown(() async {
        messenger.setMockMethodCallHandler(channel, null);
        await bridge.close();
        await temp.delete(recursive: true);
      });
      final file = await File(p.join(temp.path, '原图.png')).writeAsBytes([1, 2]);
      final actions = <MethodCall>[];
      String? selection;
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'downloads':
            return temp.path;
          case 'chooseFolder':
            return <String>[?selection];
          case 'captureChat':
            return Uint8List.fromList([1, 2, 3]);
          case 'paste':
            expect(call.arguments, 'chat');
            return [file.path];
          case 'dragChatFiles':
            actions.add(call);
            return true;
          case 'open':
          case 'copy':
          case 'reveal':
            actions.add(call);
            return null;
          default:
            fail('Unexpected native operation ${call.method}');
        }
      });
      Future<dynamic> pick() => bridge.call('pickContentRoot', {});
      Future<dynamic> activate(Object? path) =>
          bridge.call('setContentRoot', {'path': path});
      Future<dynamic> reveal(String path) =>
          bridge.call('revealChatFile', {'path': path});
      Future<File> attachment(Directory root) async {
        final dir = await Directory(
          p.join(root.path, 'Files', 'a' * 64, 'b' * 64),
        ).create(recursive: true);
        return File(p.join(dir.path, '文件.txt')).writeAsString('data');
      }

      final before = await attachment(original);
      expect(await pick(), isNull);
      selection = file.path;
      await expectLater(pick(), throwsFormatException);
      selection = choice.path;
      expect(await pick(), choice.path);
      expect(await choice.list().isEmpty, isTrue);
      await reveal(before.path);
      final after = await attachment(next);
      await expectLater(reveal(after.path), throwsFormatException);
      final link = await Link(p.join(temp.path, 'Chats')).create(next.path);
      for (final invalid in [
        null,
        'Chats',
        choice.path,
        link.path,
        p.join(choice.path, '..', 'Chats'),
        r'\\server\share\Chats',
      ]) {
        await expectLater(activate(invalid), throwsFormatException);
      }
      await link.delete();
      await reveal(before.path);
      await activate(next.path);
      expect((await bridge.call('info', {}))['chatRoot'], original.path);
      await expectLater(reveal(before.path), throwsFormatException);
      await expectLater(
        bridge.call('captureChat', {
          'dir': p.join(original.path, 'Files', 'Import', 'e' * 64),
        }),
        throwsFormatException,
      );
      final inbox = await Directory(
        p.join(next.path, 'Files', 'Import', 'f' * 64),
      ).create(recursive: true);
      expect(await bridge.call('captureChat', {'dir': inbox.path}), 1);
      expect(await bridge.call('paste', {'dir': inbox.path}), 1);
      expect(await inbox.list().length, 2);
      actions.clear();
      await reveal(after.path);
      await bridge.call('open', {'path': after.path});
      await bridge.call('copy', {'path': after.path});
      expect(
        await bridge.call('dragChatFiles', {
          'paths': [after.path],
        }),
        isTrue,
      );
      expect(actions.map((c) => c.method), [
        'reveal',
        'open',
        'copy',
        'dragChatFiles',
      ]);
      expect(actions.last.arguments, [after.path]);
      await activate(original.path);
      await reveal(before.path);
      await expectLater(reveal(after.path), throwsFormatException);
    },
  );

  test('Windows capture and paste only stage the selected chat files', () async {
    final profile = await Directory.systemTemp.createTemp('syncdesk-paste-');
    final bridge = WindowsBridge(store: WindowsStore(directory: profile));
    const channel = MethodChannel('syncdesk/native');
    addTearDown(() async {
      messenger.setMockMethodCallHandler(channel, null);
      await bridge.close();
      await profile.delete(recursive: true);
    });
    final dir = await Directory(
      p.join(profile.path, 'Chats', 'Files', 'Import', 'a' * 64),
    ).create(recursive: true);
    final inputs = [
      await File(p.join(profile.path, '照片.jpg')).writeAsString('photo'),
      await File(p.join(profile.path, '录屏.mp4')).writeAsString('video'),
    ];
    final calls = <String>[];
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNgYAAAAAMAASsJTYQAAAAASUVORK5CYII=',
    );
    var cancel = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'captureChat') {
        expect(call.arguments, isNull);
        return cancel ? Uint8List(0) : png;
      }
      if (call.method == 'paste') {
        expect(call.arguments, 'chat');
        return cancel ? <String>[] : [for (final f in inputs) f.path];
      }
      fail('unexpected action: ${call.method}');
    });
    final args = {'dir': dir.path};
    await expectLater(
      bridge.call('captureChat', {'dir': profile.path}),
      throwsFormatException,
    );
    final link = await Link(
      p.join(dir.parent.path, 'b' * 64),
    ).create(profile.path);
    await expectLater(
      bridge.call('captureChat', {'dir': link.path}),
      throwsFormatException,
    );
    await link.delete();
    expect(calls, isEmpty);
    expect(await bridge.call('captureChat', args), 0);
    expect(await bridge.call('paste', args), 0);
    expect(await dir.list().isEmpty, isTrue);
    cancel = false;
    expect(await bridge.call('captureChat', args), 1);
    final image = await dir.list().single;
    expect(p.extension(image.path), '.png');
    expect(await File(image.path).readAsBytes(), png);
    expect(await bridge.call('paste', args), 2);
    for (final f in inputs) {
      final copy = File(p.join(dir.path, p.basename(f.path)));
      expect(await copy.readAsBytes(), await f.readAsBytes());
    }
    expect(calls, ['captureChat', 'paste', 'captureChat', 'paste']);
  });

  test(
    'chat drag-out checks the entire selection and preserves equal basenames',
    () async {
      final profile = await Directory.systemTemp.createTemp(
        'syncdesk-drag-test-',
      );
      final bridge = WindowsBridge(store: WindowsStore(directory: profile));
      const channel = MethodChannel('syncdesk/native');
      final calls = <MethodCall>[];
      var dropped = true;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return dropped;
      });
      addTearDown(() async {
        messenger.setMockMethodCallHandler(channel, null);
        await bridge.close();
        await profile.delete(recursive: true);
      });
      Future<dynamic> drag(List<Object?> paths) =>
          bridge.call('dragChatFiles', {'paths': paths});
      final root = p.join(profile.path, 'Chats', 'Files', 'a' * 64);
      Future<File> attachment(String id, String data) async {
        final folder = await Directory(
          p.join(root, id),
        ).create(recursive: true);
        return File(p.join(folder.path, '同名 文件.txt')).writeAsString(data);
      }

      final first = await attachment('b' * 64, 'first');
      final second = await attachment('c' * 64, 'second');
      expect(await drag([first.path, second.path, first.path]), isTrue);
      expect(calls.single.method, 'dragChatFiles');
      expect(calls.single.arguments, [first.path, second.path]);
      calls.clear();
      dropped = false;
      expect(await drag([second.path]), isFalse);
      expect(calls.single.arguments, [second.path]);
      expect(await first.readAsString(), 'first');
      expect(await second.readAsString(), 'second');
      calls.clear();
      final db = await File(
        p.join(profile.path, 'Chats', 'messages.sqlite'),
      ).writeAsString('private');
      final link = await Link(p.join(root, 'd' * 64)).create(first.parent.path);
      for (final invalid in [
        db.path,
        first.parent.path,
        p.join(root, 'missing.txt'),
        p.join(first.parent.path, 'missing.txt'),
        p.join(link.path, p.basename(first.path)),
        r'\\server\share\file.txt',
        r'C:\Windows\file.txt',
        null,
        42,
      ]) {
        await expectLater(drag([first.path, invalid]), throwsFormatException);
      }
      await expectLater(drag([]), throwsFormatException);
      await expectLater(
        drag(List.filled(513, first.path)),
        throwsFormatException,
      );
      expect(calls, isEmpty);
    },
  );

  test(
    'web links and attachment selection use separate restricted native actions',
    () async {
      final profile = await Directory.systemTemp.createTemp(
        'syncdesk-shell-test-',
      );
      final bridge = WindowsBridge(store: WindowsStore(directory: profile));
      final calls = <MethodCall>[];
      const channel = MethodChannel('syncdesk/native');
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      addTearDown(() async {
        messenger.setMockMethodCallHandler(channel, null);
        await bridge.close();
        await profile.delete(recursive: true);
      });
      final root = p.join(profile.path, 'Chats', 'Files');
      final dir = await Directory(
        p.join(root, 'a' * 64, 'b' * 64),
      ).create(recursive: true);
      final attachment = await File(
        p.join(dir.path, '相机照片.CR3'),
      ).writeAsString('data');
      await bridge.call('revealChatFile', {'path': attachment.path});
      expect(calls.single.method, 'reveal');
      expect(calls.single.arguments, attachment.path);
      await bridge.call('open', {'path': attachment.path});
      expect(calls.last.method, 'open');
      for (final url in [
        'https://example.org/path?a=1&b=2#fragment',
        'http://[::1]:8080/abc',
      ]) {
        await bridge.call('openWebLink', {'url': url});
        expect(calls.last.method, 'open');
        expect(calls.last.arguments, url);
      }
      calls.clear();
      for (final url in [
        'file:///C:/example.txt',
        'javascript:alert(1)',
        'shell:Downloads',
        'ms-settings:bluetooth',
        'https://user:pass@example.org',
        'http://@example.com',
        'https://example.org%40another.org/',
        'https://example.org/%0aextra',
        'http://example.org:70000',
        'https://bad..host',
        'https:///',
        'https://example.org\\other',
        'https://example.org"bad',
        null,
      ]) {
        await expectLater(
          bridge.call('openWebLink', {'url': url}),
          throwsFormatException,
        );
      }
      final db = await File(
        p.join(profile.path, 'Chats', 'messages.sqlite'),
      ).writeAsString('private');
      final temp = await File(
        p.join(root, 'staging.tmp'),
      ).writeAsString('private');
      final outside = await File(
        p.join(profile.path, 'outside.jpg'),
      ).writeAsString('other');
      for (final path in [
        outside.path,
        db.path,
        temp.path,
        dir.path,
        p.join(dir.path, 'missing.txt'),
        null,
      ]) {
        await expectLater(
          bridge.call('revealChatFile', {'path': path}),
          throwsFormatException,
        );
      }
      expect(calls, isEmpty);
    },
  );
  test(
    'Windows file selection, open allowlist, single-use drop credentials',
    () async {
      final profile = await Directory.systemTemp.createTemp(
        'syncdesk-windows-test-',
      );
      addTearDown(() async {
        if (await profile.exists()) await profile.delete(recursive: true);
      });
      final bridge = WindowsBridge(store: WindowsStore(directory: profile));
      final docs = await Directory(
        p.join(profile.path, 'Chats', 'Import', 'batch'),
      ).create(recursive: true);
      final path = p.join(profile.path, '聊天文件.pdf');
      await File(path).writeAsString('source');
      final other = await File(
        p.join(profile.path, 'untrusted.exe'),
      ).writeAsString('stub');
      int opens = 0;
      messenger.setMockMethodCallHandler(
        const MethodChannel('syncdesk/native'),
        (call) async {
          if (call.method == 'downloads') return profile.path;
          if (call.method == 'chooseFiles') return [path, path];
          if (call.method == 'open') {
            opens++;
            return null;
          }
          fail('unexpected: ${call.method}');
        },
      );
      final events = <Map>[];
      final cancel = listenDrops(
        (event) => events.add(jsonDecode(event) as Map),
      );
      try {
        final info = await bridge.call('info', {});
        expect(info['chatRoot'], p.join(profile.path, 'Chats'));
        expect(await bridge.call('import', {'dir': docs.path}), 2);
        expect(
          await File(p.join(docs.path, '聊天文件.pdf')).readAsString(),
          'source',
        );
        expect(
          await File(p.join(docs.path, '聊天文件 (2).pdf')).readAsString(),
          'source',
        );
        await bridge.call('open', {'path': path});
        await expectLater(
          bridge.call('open', {'path': other.path}),
          throwsFormatException,
        );
        expect(opens, 1);
        await messenger.handlePlatformMessage(
          'syncdesk/drop',
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('drop', {
              'paths': [path],
              'x': 150.0,
              'y': 228.0,
            }),
          ),
          null,
        );
        expect(events.map((e) => e['kind']), ['prepare', 'drop']);
        expect(events.last.containsKey('paths'), false);
        expect(events.first['serial'], events.last['serial']);
        final token = events.last['token'];
        expect(
          token,
          matches(
            RegExp(
              r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
            ),
          ),
        );
        expect(await bridge.call('claimDrop', {'token': token}), [path]);
        await expectLater(
          bridge.call('claimDrop', {'token': token}),
          throwsFormatException,
        );
      } finally {
        cancel();
        await bridge.close();
        messenger.setMockMethodCallHandler(
          const MethodChannel('syncdesk/native'),
          null,
        );
      }
    },
  );
}
