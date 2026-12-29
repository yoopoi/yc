import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_everything/bridge/windows_store.dart';

void main() {
  if (!Platform.isWindows) return;
  late Directory sandbox, profile;
  late WindowsStore store;
  late File encrypted, legacy;
  const value =
      '{"name":"我的本地 📁","key":"fake-key","cert":"fake-cert","trusted":{}}';

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('syncdesk-storage-');
    profile = Directory(p.join(sandbox.path, 'SyncDesk'));
    store = WindowsStore(directory: profile);
    encrypted = File(p.join(profile.path, 'settings.dpapi'));
    legacy = File(p.join(profile.path, 'settings.enc'));
  });
  tearDown(() async {
    final path = await sandbox.resolveSymbolicLinks();
    final parent = await Directory.systemTemp.resolveSymbolicLinks();
    if (p.isWithin(parent, path) &&
        p.basename(path).startsWith('syncdesk-storage-')) {
      await sandbox.delete(recursive: true);
    }
  });

  test('DPAPI survives an app restart and keeps writes in order', () async {
    expect(await store.load(), isNull);
    await Future.wait([
      store.save('first'),
      store.save('second'),
      store.save(value),
    ]);
    expect(await WindowsStore(directory: profile).load(), value);
    final bytes = await encrypted.readAsBytes();
    expect(latin1.decode(bytes), isNot(contains('fake-key')));
    expect(profile.listSync().map((f) => f.path), [encrypted.path]);
    await encrypted.writeAsBytes(bytes.take(12).toList());
    await expectLater(store.load(), throwsFormatException);
    expect(await encrypted.readAsBytes(), bytes.take(12));
  });

  test('legacy settings are never silently reset or overwritten', () async {
    await profile.create();
    await legacy.writeAsString('old');
    await expectLater(store.load(), throwsFormatException);
    await expectLater(store.save(value), throwsFormatException);
    expect(await encrypted.exists(), isFalse);
    expect(await legacy.readAsString(), 'old');
  });

  if (!const bool.fromEnvironment('SYNC_DESK_TEST_UPGRADE')) return;

  test(
    'once-only legacy migration and preservation on subsequent updates',
    () async {
      await profile.create();
      final exe = p.absolute(
        'desktop',
        'legacy-electron',
        'node_modules',
        'electron',
        'dist',
        'electron.exe',
      );
      final fixture = File(p.join(sandbox.path, 'old.cjs'));
      await fixture.writeAsString('''
const { app, safeStorage } = require("electron");
const fs = require("node:fs");
const path = require("node:path");
const root = path.join(process.env.APPDATA, "SyncDesk");
app.setPath("userData", root);
app.disableHardwareAcceleration();
app.whenReady().then(async () => {
  const bytes = await safeStorage.encryptStringAsync(${jsonEncode(value)});
  fs.writeFileSync(path.join(root, "settings.enc"), bytes, {flag:"wx"});
  app.quit();
}).catch(() => app.exit(1));
''');
      Future<void> run(String script) async {
        final result = await Process.run(
          exe,
          [script, '--user-data-dir=${profile.path}', '--migrate-syncdesk'],
          environment: {'APPDATA': sandbox.path},
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
      }

      await run(fixture.path);
      final original = await legacy.readAsBytes();
      final script = p.absolute('tool', 'migrate-windows-profile.cjs');
      await run(script);
      expect(await store.load(), value);
      await store.save('next');
      await run(script);
      expect(await store.load(), 'next');
      expect(await legacy.readAsBytes(), original);
    },
  );
}
