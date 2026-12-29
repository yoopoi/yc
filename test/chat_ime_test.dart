import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_everything/main.dart';
import 'package:sync_everything/ui/kit.dart';

Finder _field(String name) => find.byKey(ValueKey(name));

Future<List<J>> _open(WidgetTester t) async {
  t.view.physicalSize = const Size(1200, 800);
  t.view.devicePixelRatio = 1;
  addTearDown(() {
    t.view.reset();
    display.value = (eink: false, power: false);
    appearance.value = 'system';
  });
  final searches = <J>[];
  Future<J> call(String op, J args) async {
    if (op == 'state') {
      return {
        'devices': [
          {
            'id': 'a' * 64,
            'platform': 'Windows',
            'name': '本机',
            'self': true,
            'online': true,
          },
          for (final (id, name) in [('b', '工作平板'), ('c', '测试手机')])
            {
              'id': id * 64,
              'platform': 'Android',
              'name': name,
              'paired': true,
              'online': true,
            },
        ],
        'networks': [],
        'chats': [],
      };
    }
    if (op == 'chatSearch') searches.add(args);
    return {'messages': <J>[]};
  }

  await t.pumpWidget(SyncDesk(call: call));
  await t.pumpAndSettle();
  return searches;
}

// Drive the platform text input connection, including candidate changes that
// do not change the text itself. enterText() skips these IME transitions.
Future<void> _edit(
  WidgetTester t,
  Finder field,
  String text, {
  int? composingFrom,
}) async {
  final before = t.widget<CupertinoTextField>(field);
  expect(before.focusNode!.hasPrimaryFocus, isTrue);
  final value = TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: text.length),
    composing: composingFrom == null
        ? TextRange.empty
        : TextRange(start: composingFrom, end: text.length),
  );
  t.testTextInput.updateEditingValue(value);
  await t.pump();
  await t.pump(const Duration(milliseconds: 260));
  final after = t.widget<CupertinoTextField>(field);
  expect(after.focusNode, same(before.focusNode));
  expect(after.focusNode!.hasPrimaryFocus, isTrue);
  expect(after.controller!.value, value);
}

void main() {
  final windows = TargetPlatformVariant.only(TargetPlatform.windows);
  testWidgets(
    'conversation filter waits for IME commit and submits only the Chinese query',
    (t) async {
      final searches = await _open(t);
      final field = _field('conversation-search');
      await t.showKeyboard(field);
      await _edit(t, field, 'gongzuo', composingFrom: 0);
      // Keep the candidate alive across the device refresh and a search action.
      await t.pump(const Duration(milliseconds: 1200));
      await t.testTextInput.receiveAction(TextInputAction.search);
      await t.pump();
      expect(_field('library-search'), findsNothing);
      expect(find.text('工作平板'), findsOneWidget);
      expect(find.text('测试手机'), findsOneWidget);
      expect(searches, isEmpty);
      await _edit(t, field, '工作', composingFrom: 0);
      expect(find.text('测试手机'), findsOneWidget);
      await _edit(t, field, '工作');
      expect(find.text('工作平板'), findsOneWidget);
      expect(find.text('测试手机'), findsNothing);
      await t.testTextInput.receiveAction(TextInputAction.search);
      await t.pumpAndSettle();
      final global = t.widget<CupertinoTextField>(_field('library-search'));
      expect(global.controller!.text, '工作');
      expect(searches.single['query'], '工作');
      expect(searches.single['device'], isNull);
      await t.pumpWidget(const SizedBox.shrink());
    },
    variant: windows,
  );

  for (final global in [true, false]) {
    testWidgets(
      'Chinese IME keeps preedit out of history requests, global=$global',
      (t) async {
        final searches = await _open(t);
        await t.tap(
          _field(global ? 'chat-global-search' : 'chat-library-open'),
        );
        await t.pumpAndSettle();
        final field = _field('library-search');
        await t.showKeyboard(field);
        searches.clear();
        await _edit(t, field, 'xiangmu', composingFrom: 0);
        await t.testTextInput.receiveAction(TextInputAction.search);
        await t.pump();
        await _edit(t, field, '项目', composingFrom: 0);
        expect(searches, isEmpty);
        await _edit(t, field, '项目');
        expect(searches.single['query'], '项目');
        expect(searches.single['device'], global ? null : 'a' * 64);

        // Only the suffix belongs to the second IME session.
        await _edit(t, field, '项目jindu', composingFrom: 2);
        await _edit(t, field, '项目进度', composingFrom: 2);
        expect(searches, hasLength(1));
        t.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: '项目进度',
            selection: TextSelection.collapsed(offset: 4),
          ),
        );
        await t.testTextInput.receiveAction(TextInputAction.search);
        await t.pump(const Duration(milliseconds: 300));
        expect(searches.map((args) => args['query']), ['项目', '项目进度']);
        await t.pumpWidget(const SizedBox.shrink());
      },
      variant: windows,
    );
  }
}
