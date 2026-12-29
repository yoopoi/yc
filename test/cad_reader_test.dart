import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sync_everything/viewers/cad/cad_reader.dart';
import 'package:sync_everything/viewers/documents/preview.dart';

typedef Json = Map<String, dynamic>;

void main() {
  const source = 'http://127.0.0.1:2020/attachment/test';
  const header = '0\nSECTION\n2\nENTITIES\n';
  const body =
      '0\nLINE\n8\n最后一层\n10\n1\n20\n2\n11\n3\n21\n4\n0\nENDSEC\n0\nEOF';
  test('DXF stream is incremental past the document buffer limit', () async {
    final block = utf8.encode('999\n${'x' * 65531}\n');
    final prefix = utf8.encode(header), end = utf8.encode(body);
    final total = prefix.length + block.length * 520 + end.length;
    expect(total, greaterThan(32 << 20));
    Stream<List<int>> input() async* {
      yield prefix;
      for (int i = 0; i < 520; i++) {
        yield block;
      }
      yield end;
    }

    final image = await readDxf(
      input(),
      total,
      cancelled: () => false,
      progress: (_) {},
    );
    expect(image.entities.single.layer, '最后一层');
    expect(image.entities.single.points.last.y, 4);
  });

  test('DXF detects a changed length and cancels a discarded read', () async {
    final bytes = utf8.encode(header + body);
    Future<Drawing> read(int length, bool stop) => readDxf(
      Stream.value(bytes),
      length,
      cancelled: () => stop,
      progress: (_) {},
    );
    await expectLater(read(bytes.length - 1, false), throwsFormatException);
    await expectLater(read(bytes.length + 1, false), throwsFormatException);
    await expectLater(read(bytes.length, true), throwsFormatException);
  });

  testWidgets(
    'pending CAD session cancels by request, stale native reply is closed',
    (t) async {
      final opened = Completer<Json>();
      final closed = <Json>[];
      late String request;
      await t.pumpWidget(
        CupertinoApp(
          home: CadReader(
            url: source,
            name: 'A.dwg',
            size: 210,
            call: (op, args) async {
              if (op == 'cadOpen') {
                request = args['request'];
                return opened.future;
              }
              expect(op, 'cadClose');
              closed.add(args);
              return {};
            },
          ),
        ),
      );
      await t.pumpWidget(const SizedBox.shrink());
      expect(closed.single, {'request': request});
      opened.complete({'session': 'later'});
      await t.pump();
      expect(closed.last, {'session': 'later'});
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('remote drawing reports progress only for the active request', (
    t,
  ) async {
    final opened = Completer<Json>();
    late String request;
    var polls = 0;
    await t.pumpWidget(
      CupertinoApp(
        home: CadReader(
          url: source,
          name: '设计图纸.dwg',
          remote: true,
          size: 10000,
          call: (op, args) async {
            if (op == 'cadOpen') {
              request = args['request'];
              return opened.future;
            }
            if (op == 'viewerProgress') {
              expect(args['request'], request);
              polls++;
              return {'received': 1800, 'total': 10000};
            }
            expect(op, 'cadClose');
            return {};
          },
        ),
      ),
    );
    await t.pump(const Duration(milliseconds: 450));
    await t.pump();
    expect(find.textContaining('18%'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(seconds: 2));
    expect(polls, 1);
    opened.complete({'session': 'late'});
    await t.pump();
    expect(t.takeException(), isNull);
  });

  testWidgets('unsupported native ABI reads a saved large DXF in place', (
    t,
  ) async {
    final prefix = utf8.encode(header), end = utf8.encode(body);
    final chunk = utf8.encode('999\n${'x' * 65531}\n');
    int requests = 0;
    const count = 135;
    final size = prefix.length + chunk.length * count + end.length;
    Stream<Uint8List> input() async* {
      yield prefix;
      for (var i = 0; i < count; i++) {
        yield chunk;
      }
      yield end;
    }

    await http.runWithClient(
      () async {
        await t.pumpWidget(
          CupertinoApp(
            home: CadReader(
              url: source,
              name: '道路.DXF',
              size: size,
              call: (op, args) async {
                if (op == 'cadOpen') {
                  throw const FormatException('此设备不支持原生 CAD');
                }
                expect(op, 'cadClose');
                return {};
              },
            ),
          ),
        );
        // Each slice gives control back to the event queue even if the
        // progress bar hasn't advanced enough to schedule another frame.
        for (int n = 0; n < 160 && find.text('最后一层').evaluate().isEmpty; n++) {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await t.pump(const Duration(milliseconds: 16));
        }
        await t.pumpAndSettle();
        expect(requests, 1);
        expect(find.textContaining('下载后'), findsNothing);
        expect(
          find.text('最后一层'),
          findsOneWidget,
          reason: t
              .widgetList<Text>(find.byType(Text))
              .map((t) => t.data)
              .join(' '),
        );
        expect(t.takeException(), isNull);
      },
      () => MockClient.streaming((req, _) async {
        requests++;
        expect(req.url.toString(), source);
        return http.StreamedResponse(input(), 200, contentLength: size);
      }),
    );
  });
}
