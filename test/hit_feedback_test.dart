import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/ui/kit.dart';

const _half = Duration(milliseconds: 50);

Future<void> _show(WidgetTester tester, {Color? hover}) async {
  await tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: ColoredBox(
        color: sheetTone,
        child: Center(
          child: Hit(
            const SizedBox(width: 128, height: 48),
            () {},
            hover: hover,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

// Read the frame's interpolated decoration, not the AnimatedContainer target.
Color? _fill(WidgetTester tester) {
  final box = tester.widget<DecoratedBox>(
    find.descendant(of: find.byType(Hit), matching: find.byType(DecoratedBox)),
  );
  return (box.decoration as BoxDecoration).color;
}

void _expectTint(WidgetTester tester, Color target, double opacity) {
  final actual = _fill(tester)!;
  expect(actual.a, closeTo(target.a * opacity, .001));
  final blended = Color.alphaBlend(actual, sheetTone);
  final expected = Color.alphaBlend(
    target.withValues(alpha: target.a * opacity),
    sheetTone,
  );
  expect(blended.toARGB32(), expected.toARGB32());
}

void main() {
  tearDown(() {
    appearance.value = 'system';
    display.value = (eink: false, power: false);
  });

  for (final theme in ['light', 'dark']) {
    testWidgets('mouse hover, release and exit preserve the $theme tint', (
      tester,
    ) async {
      appearance.value = theme;
      final focus = FocusManager.instance;
      final original = focus.highlightStrategy;
      addTearDown(() => focus.highlightStrategy = original);
      focus.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
      await _show(tester);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      const outside = Offset(1, 1);
      final center = tester.getCenter(find.byType(Hit));
      await mouse.addPointer(location: outside);
      await mouse.moveTo(center);
      await tester.pump();
      await tester.pump(_half);
      _expectTint(tester, pale, .5);
      await tester.pumpAndSettle();
      _expectTint(tester, pale, 1);
      await mouse.down(center);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();
      _expectTint(tester, adaptive(0xffdfeaff, 0xff2b507e), 1);
      await mouse.up();
      await tester.pump();
      await tester.pump(_half);
      expect(_fill(tester)!.a, 1);
      await tester.pumpAndSettle();
      _expectTint(tester, pale, 1);
      await mouse.moveTo(outside);
      await tester.pump();
      await tester.pump(_half);
      _expectTint(tester, pale, .5);
      await tester.pumpAndSettle();
      expect(_fill(tester)?.a ?? 0, 0);
      await mouse.removePointer();
    });
  }

  testWidgets(
    'touch and interrupted release preserve custom translucent tints',
    (tester) async {
      const tint = Color(0x80eff5fd);
      await _show(tester, hover: tint);
      final touch = await tester.startGesture(
        tester.getCenter(find.byType(Hit)),
      );
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump(_half);
      _expectTint(tester, tint, .5);
      await touch.up();
      await tester.pump();
      await tester.pump(_half);
      _expectTint(tester, tint, .25);
      await tester.pumpAndSettle();
      expect(_fill(tester)?.a ?? 0, 0);
    },
  );

  testWidgets('e-ink shows press and cancel without intermediate frames', (
    tester,
  ) async {
    display.value = (eink: true, power: false);
    await _show(tester);
    final touch = await tester.startGesture(tester.getCenter(find.byType(Hit)));
    await tester.pump(const Duration(milliseconds: 120));
    _expectTint(tester, const Color(0xffdfeaff), 1);
    await touch.cancel();
    await tester.pump();
    expect(_fill(tester)?.a ?? 0, 0);
  });
}
