import 'dart:io';

import 'package:sync_everything/mcp/local_bridge.dart';
import 'package:sync_everything/mcp/server.dart';

Future<void> main(List<String> args) async {
  if (args.any((a) => !const {'--stdio', '--read-only'}.contains(a))) {
    stderr.writeln('SyncDeskMcp.exe [--stdio] [--read-only]');
    exitCode = 64;
    return;
  }
  if (!Platform.isWindows) {
    stderr.writeln('Windows only');
    exitCode = 1;
    return;
  }
  final client = LocalBridgeClient();
  final server = McpServer(client.call, readOnly: args.contains('--read-only'));
  try {
    await server.serve(stdin, stdout.add);
    await stdout.flush();
  } on IOException {
    // The parent disconnected. Never attempt to re-submit a send.
  }
}
