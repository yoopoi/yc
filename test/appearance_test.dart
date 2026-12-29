import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

void main() {
  for (final width in [360.0, 1180.0]) {
    testWidgets(
      'system and explicit appearance preserve the open settings page at $width',
      (tester) async {
        tester.view.physicalSize = Size(width, 880);
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.platformBrightnessTestValue =
            Brightness.light;
        addTearDown(() {
          tester.view.reset();
          tester.platformDispatcher.clearPlatformBrightnessTestValue();
          display.value = (eink: false, power: false);
          appearance.value = 'system';
        });
        final prefs = <String, dynamic>{'eink': false, 'theme': 'system'};
        Future<J> invoke(String op, J args) async {
          if (op == 'display') {
            prefs.addAll(args);
            return prefs;
          }
          return {
            ...prefs,
            'devices': [
              {
                'id': 'ab' * 32,
                'name': 'My phone',
                'platform': 'Android',
                'self': true,
                'online': true,
                'paired': true,
                'stats': <String, dynamic>{},
              },
            ],
            'root': 'Shared',
            'networks': [],
            'offers': [],
            'tasks': [],
          };
        }

        await tester.pumpWidget(SyncDesk(call: invoke, home: Workspace(call: invoke)));
        await tester.pumpAndSettle();
        final workspace = find.byType(Workspace);
        void check(Brightness value) {
          final c = tester.element(workspace);
          expect(CupertinoTheme.of(c).brightness, value);
          expect(MediaQuery.platformBrightnessOf(c), value);
          expect(CupertinoTheme.of(c).scaffoldBackgroundColor, white);
          expect(darkMode, value == Brightness.dark);
          final foreground = ink.computeLuminance();
          final background = white.computeLuminance();
          final lighter = foreground > background ? foreground : background;
          final darker = foreground < background ? foreground : background;
          expect((lighter + .05) / (darker + .05), greaterThan(7));
        }

        check(Brightness.light);
        final settings = find.text('设置').evaluate().isEmpty
            ? find.byIcon(I.settings)
            : find.text('设置');
        await tester.tap(settings.first);
        await tester.pumpAndSettle();
        expect(find.text('外观'), findsOneWidget);
        tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
        await tester.pumpAndSettle();
        check(Brightness.dark);
        Future<void> choose(String name) async {
          final button = find.text(name).first;
          await tester.ensureVisible(button);
          await tester.pumpAndSettle();
          await tester.tap(button);
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
        }

        await choose('浅色');
        check(Brightness.light);
        expect(prefs['theme'], 'light');
        tester.platformDispatcher.platformBrightnessTestValue =
            Brightness.light;
        await tester.pumpAndSettle();
        await choose('深色');
        check(Brightness.dark);
        prefs['eink'] = true;
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpAndSettle();
        check(Brightness.light);
        expect(find.text('高对比浅色'), findsOneWidget);
        expect(prefs['theme'], 'dark');
        prefs['eink'] = false;
        await tester.pump(const Duration(seconds: 6));
        await tester.pumpAndSettle();
        check(Brightness.dark);
        await choose('跟随系统');
        check(Brightness.light);
        expect(find.text('外观'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
