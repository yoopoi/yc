import 'dart:io';
import 'local_bridge.dart';
import 'tools.dart';

/// Owned by the desktop, independently of any restrictions requested by a
/// particular stdio client. This is deliberately outside the network RPCs.
final class McpAccess {
  McpAccess({
    required ToolHandler invoke,
    required this.save,
    Directory? directory,
  }) : _directory = directory,
       _invoke = invoke;

  final ToolHandler _invoke;
  final Future<void> Function(String) save;
  final Directory? _directory;
  late final _host = LocalBridgeHost(invoke: dispatch, directory: _directory);
  static const modes = {'off', 'read', 'write'};
  String _mode = 'off';
  String get mode => _mode;
  bool _changing = false;
  bool _closed = false;

  Future<McpJson> dispatch(String tool, McpJson args) async {
    if (_closed ||
        _changing ||
        _mode == 'off' ||
        !allowsMcpTool(tool, readOnly: _mode != 'write')) {
      throw const FormatException('此工具未获授权。请检查硬传设置中的 MCP 权限。');
    }
    return _invoke(tool, args);
  }

  Future<void> restore(Object? setting) async {
    if (setting is! String || !modes.contains(setting) || setting == 'off') {
      return;
    }
    try {
      await _host.start();
      _mode = setting;
    } catch (_) {
      _mode =
          'off'; // A local integration failure must not prevent normal chat.
    }
  }

  Future<void> change(Object? next) async {
    if (_changing || _closed) throw const FormatException('正在调整 MCP 权限，请稍后重试。');
    if (next is! String || !modes.contains(next)) {
      throw const FormatException('无效的访问选项');
    }
    if (next == _mode) return;
    _changing = true;
    final old = _mode;
    try {
      if (old == 'off') await _host.start();
      await save(next);
      _mode = next;
      if (next == 'off') await _host.close();
    } catch (_) {
      if (old == 'off') await _host.close();
      throw const FormatException('无法修改 MCP 权限，请检查本机配置。');
    } finally {
      _changing = false;
    }
  }

  Future<void> close() async {
    _closed = true;
    if (_mode != 'off' || _changing) await _host.close();
  }
}
