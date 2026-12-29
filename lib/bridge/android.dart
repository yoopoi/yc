import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import '../engine/desk.dart';
import '../engine/storage.dart';
import '../mcp/access.dart';
import 'drop_stub.dart' show claimDesktopDrop;
import 'windows.dart';
import 'local_html.dart';

const _channel = MethodChannel('syncdesk/native');
final _windows = WindowsBridge();
final _engine = Desk((op, args) async {
  try {
    if (Platform.isWindows) return await _windows.call(op, args);
    if (op == 'claimDrop' && (Platform.isMacOS || Platform.isLinux)) {
      return claimDesktopDrop(args['token']);
    }
    return await _channel.invokeMethod(op, args);
  } on PlatformException catch (e) {
    throw FormatException(e.message ?? '系统操作失败');
  }
});
final _mcp = McpAccess(
  invoke: _engine.mcpCall,
  save: (mode) async {
    final old = _engine.settings['mcpMode'];
    _engine.settings['mcpMode'] = mode;
    try {
      await _engine.persist();
    } catch (_) {
      _engine.settings['mcpMode'] = old;
      rethrow;
    }
  },
);
AppLifecycleListener? listener;
Future<void> initialize() async {
  final desktop = Platform.isWindows || Platform.isMacOS || Platform.isLinux;
  // Never expose phone storage during startup before checking visibility.
  await _engine.start(activate: desktop);
  if (desktop) {
    if (Platform.isWindows) await _mcp.restore(_engine.settings['mcpMode']);
    // Minimized PCs remain available. On a real close, flush queued work and
    // SQLite before allowing the Flutter window to destroy the Dart isolate.
    Future<void>? stopping;
    Future<void> stop() => stopping ??= Platform.isWindows
        ? _mcp.close().whenComplete(_engine.stop).whenComplete(_windows.close)
        : _engine.stop();
    listener = AppLifecycleListener(
      onExitRequested: () async {
        await stop();
        return AppExitResponse.exit;
      },
      onDetach: stop,
    );
    return;
  }
  StreamSubscription<dynamic>? network;
  if (Platform.isAndroid) {
    network = const EventChannel('syncdesk/network')
        .receiveBroadcastStream()
        .listen(
          (_) => _engine.networkChanged(),
          onError: (_) {}, // The regular heartbeat remains available.
        );
  }
  listener = AppLifecycleListener(
    onHide: () => _engine.setActive(false),
    onPause: () => _engine.setActive(false),
    onShow: () => _engine.setActive(true),
    onResume: () => _engine.setActive(true),
    onDetach: () {
      unawaited(network?.cancel());
      listener?.dispose();
      listener = null;
      unawaited(_engine.stop());
    },
  );
  final state = WidgetsBinding.instance.lifecycleState;
  if (state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive) {
    await _engine.setActive(true);
  }
}

Future<Json> invoke(String op, [Json args = const {}]) async {
  try {
    if (op == 'openWebLink') {
      if (Platform.isWindows) {
        await _windows.call(op, args);
      } else {
        await _channel.invokeMethod<bool>(op, args);
      }
      return {};
    }
    if (op == 'openHtmlFile') {
      await openHtmlDocument(
        args['url'],
        dark: args['dark'] == true,
        eink: args['eink'] == true,
      );
      return {};
    }
    if (Platform.isWindows && op == 'mcpAccess') {
      await _mcp.change(args['mode']);
      return {'mode': _mcp.mode};
    }
    final result = await _engine.call(op, args);
    if (Platform.isWindows && op == 'state') result['mcpMode'] = _mcp.mode;
    return result;
  } on PlatformException catch (e) {
    throw FormatException(e.message ?? '无法打开，请检查文件或链接');
  } catch (e) {
    throw FormatException(message(e));
  }
}
