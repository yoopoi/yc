import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:sync_everything/engine/desk.dart';
import 'package:sync_everything/engine/storage.dart';

Future<void> main(List<String> args) async {
  final waiting = <int, Completer<dynamic>>{};
  bool disconnected = false;
  var count = 0;
  final desk = Desk((op, params) {
    // The parent has already closed the native bridge. Task creation was
    // persisted before transferring and the transfer journal is on disk.
    if (disconnected) return Future<dynamic>.value(null);
    final seq = ++count;
    final c = waiting[seq] = Completer<dynamic>();
    stdout.writeln(jsonEncode({'seq': seq, 'op': op, 'args': params}));
    return c.future;
  });
  stdin
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(
        (line) {
          final m = jsonDecode(line) as Json;
          final c = waiting.remove(m['seq']);
          if (m['error'] != null) {
            c?.completeError(FormatException(m['error']));
          } else {
            c?.complete(m['value']);
          }
        },
        onDone: () async {
          disconnected = true;
          for (final c in waiting.values) {
            c.complete(null);
          }
          waiting.clear();
          try {
            await desk.stop().timeout(const Duration(seconds: 5));
          } finally {
            exit(0);
          }
        },
      );
  stdout.encoding = utf8;
  await desk.start(web: Directory(args.first));
  stdout.writeln(jsonEncode({'url': '${desk.origin}/#${desk.secret}'}));
}
