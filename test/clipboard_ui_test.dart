import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

class _ClipboardDesk {
  _ClipboardDesk(this.desktop, this.paper);
  final bool desktop, paper;
  final calls = <J>[], grants = <J>[];
  final peer = 'b' * 64, other = 'c' * 64;
  bool multiple = false;
  bool? allowed;
  String? failure;
  Completer<J>? pending;
  J response = {'kind': 'text', 'count': 1};

  Future<J> call(String op, J args) async {
    switch (op) {
      case 'state':
        return {
          'theme': desktop ? 'dark' : 'light',
          'eink': paper,
          'devices': [
            {
              'id': 'a' * 64,
              'name': 'Local',
              'self': true,
              'platform': desktop ? 'Windows' : 'Android',
              'online': true,
              'paired': true,
            },
            for (final id in [
              peer,
              if (multiple) ...[other, 'd' * 64, 'e' * 64],
            ])
              {
                'id': id,
                'name': 'Office',
                'platform': desktop ? 'Android' : 'Windows',
                'online': id[0] != 'd',
                'paired': id[0] != 'e',
                if (allowed != null && id == peer) 'clipboardAllowed': allowed,
                'stats': {
                  if (id == peer)
                    'clip': {'name': 'plan.dwg', 'path': 'plan.dwg'},
                },
              },
          ],
        };
      case 'clipboardPull':
        calls.add(args);
        if (failure != null) throw FormatException(failure!);
        return pending?.future ?? response;
      case 'clipboardGrant':
        grants.add(args);
        allowed = args['enabled'];
    }
    return {};
  }
}

Future<void> _show(WidgetTester t, _ClipboardDesk desk, double width) async {
  t.view.physicalSize = Size(width, 840);
  t.view.devicePixelRatio = 1;
  addTearDown(() {
    t.view.reset();
    display.value = (eink: false, power: false);
    appearance.value = 'system';
  });
  await t.pumpWidget(SyncDesk(call: desk.call, home: Workspace(call: desk.call)));
  await t.pumpAndSettle();
}

Future<void> _tap(WidgetTester t, String label) async {
  final target = find.text(label).last;
  await t.ensureVisible(target);
  await t.pumpAndSettle();
  await t.tap(target);
  await t.pumpAndSettle();
}

void main() {
  for (final width in [320.0, 390.0, 820.0, 1200.0]) {
    testWidgets('one tap in device card pulls once at $width', (t) async {
      final desk = _ClipboardDesk(width >= 800, width == 320);
      await _show(t, desk, width);
      await t.pump(const Duration(seconds: 3));
      await t.pumpAndSettle();
      expect(desk.calls, isEmpty);
      desk.pending = Completer<J>();
      await _tap(t, '获取剪贴板');
      await _tap(t, '正在获取…');
      expect(desk.calls, [
        {'device': desk.peer},
      ]);
      desk.pending!.complete({'kind': 'text', 'count': 1});
      await t.pumpAndSettle();
      expect(find.text('文字已复制到本机剪贴板，可直接粘贴'), findsOneWidget);
      expect(find.text('获取剪贴板'), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('clipboard popup targets only a chosen live paired device', (
    t,
  ) async {
    final desk = _ClipboardDesk(true, false)
      ..multiple = true
      ..response = {'kind': 'files', 'count': 2};
    await _show(t, desk, 1250);
    expect(find.text('获取剪贴板'), findsNWidgets(2));
    await _tap(t, '剪贴板');
    expect(find.text('获取'), findsNWidgets(2));
    expect(find.text('从系统剪贴板导入'), findsOneWidget);
    expect(find.text('plan.dwg'), findsOneWidget);
    expect(desk.calls, isEmpty);
    await _tap(t, 'Office · CCCCCC');
    expect(desk.calls, [
      {'device': desk.other},
    ]);
    expect(find.text('2 个文件已复制到本机剪贴板，可直接粘贴'), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'detail reports remote error, retries and controls the local grant',
    (t) async {
      final desk = _ClipboardDesk(false, false);
      await _show(t, desk, 350);
      await _tap(t, 'Office');
      desk.failure = '对方剪贴板为空';
      await _tap(t, '获取剪贴板');
      expect(find.text(desk.failure!), findsOneWidget);
      desk.failure = null;
      desk.response = {'kind': 'image', 'count': 1};
      await _tap(t, '获取剪贴板');
      expect(find.text('图片已复制到本机剪贴板，可直接粘贴'), findsOneWidget);
      expect(desk.calls, hasLength(2));
      await t.pump(const Duration(seconds: 5));
      await _tap(t, '允许对方获取本机剪贴板');
      expect(desk.grants.single, {'device': desk.peer, 'enabled': false});
      await _tap(t, '允许对方获取本机剪贴板');
      expect(desk.grants.last, {'device': desk.peer, 'enabled': true});
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
