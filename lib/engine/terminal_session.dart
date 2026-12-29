part of 'desk.dart';

const _terminalProtocol = 'syncdesk-ssh-v1';

class _TerminalSession {
  _TerminalSession(this.device, this.session, this.name);
  final String device, session, name;
  final int until = now + const Duration(hours: 1).inMilliseconds;
  bool open = false;
  Timer? deadline;
  Socket? transport, local;
  Json get view => {
    'device': device,
    'session': session,
    'name': name,
    'status': 'active',
    'until': until,
  };
}

extension _Terminals on Desk {
  Future<void> _stopNativeTerminal(String session) async {
    try {
      await native('terminalStop', {'session': session});
    } catch (_) {
      // Closing both transports also revokes the single-use native session.
    }
  }

  Future<void> _closeTerminal(_TerminalSession value) async {
    if (!identical(_terminal, value)) return;
    _terminal = null;
    value.deadline?.cancel();
    value.transport?.destroy();
    value.local?.destroy();
    if (platform == 'Windows') await _stopNativeTerminal(value.session);
  }

  void _checkTerminal(_TerminalSession value) {
    if (!active ||
        _stopping ||
        !identical(_terminal, value) ||
        !trusted.containsKey(value.device) ||
        now >= value.until ||
        platform == 'Windows' && trusted[value.device]['terminal'] != true) {
      throw const FormatException('终端会话已结束');
    }
  }

  _TerminalSession _newTerminal(String device, String session) {
    if (!active ||
        _stopping ||
        !trusted.containsKey(device) ||
        peers[device]?['online'] != true ||
        !validId(session)) {
      throw const FormatException('设备离线或未配对');
    }
    if (_terminal != null) throw const FormatException('已有终端正在连接或使用中');
    final item = _terminal = _TerminalSession(
      device,
      session,
      cleanName(peers[device]?['name']),
    );
    item.deadline = Timer(const Duration(hours: 1), () => _closeTerminal(item));
    return item;
  }

  Future<Json> _terminalRpc(String op, String peer, Json args) async {
    if (op == 'terminalGrant') {
      final enabled = args['enabled'];
      if (platform != 'Windows' || enabled is! bool) {
        throw const FormatException('只能在电脑端更改终端权限');
      }
      if (args.containsKey('request')) {
        if (args['request'] is! String || trusted.containsKey(peer)) {
          throw const FormatException('配对请求已失效，请在设备详情中设置终端权限');
        }
        setPairTerminal(peer, args['request'], enabled);
        return {};
      }
      final auth = trusted[peer];
      if (auth == null || auth['peer']['platform'] != 'Android') {
        throw const FormatException('请选择已配对的手机');
      }
      if (!enabled) onEndpointClosed(peer);
      final previous = auth['terminal'];
      auth['terminal'] = enabled;
      try {
        await persist();
      } catch (_) {
        if (enabled) auth['terminal'] = previous;
        rethrow;
      }
      return {};
    }
    if (op == 'terminalStop') {
      final value = _terminal;
      if (value != null &&
          value.device == peer &&
          value.session == args['session']) {
        await _closeTerminal(value);
      }
      return {};
    }
    final device = peers[peer];
    if (platform != 'Android' ||
        device?['platform'] != 'Windows' ||
        device?['via'] != null ||
        device?['reverse'] == true ||
        !validId(args['session']) ||
        args['publicKey'] is! String) {
      throw const FormatException('请直连已配对的 Windows 电脑');
    }
    final value = _newTerminal(peer, args['session']);
    try {
      final response = await request(
        peer,
        'terminal-connect',
        headers: {
          'connection': 'Upgrade',
          'upgrade': _terminalProtocol,
          'x-terminal-session': value.session,
          'x-terminal-key': args['publicKey'],
        },
      ).timeout(const Duration(seconds: 14));
      final hostKey = response.headers.value('x-terminal-host');
      if (response.statusCode != 101 ||
          response.headers.value('upgrade') != _terminalProtocol ||
          hostKey == null ||
          !RegExp(r'^SHA256:[A-Za-z0-9+/]{43}$').hasMatch(hostKey)) {
        await response.drain<void>();
        throw const FormatException('电脑没有提供有效的终端身份');
      }
      final socket = await response.detachSocket();
      value.transport = socket;
      _checkTerminal(value);
      value.open = true;
      // Native Android calls Desk in-process. No socket or session secret
      // ever goes through the Web renderer's JSON bridge.
      return {'socket': socket, 'fingerprint': hostKey};
    } catch (_) {
      value.transport?.destroy();
      await _closeTerminal(value);
      rethrow;
    }
  }

  Future<void> _acceptTerminal(HttpRequest req, String peer) async {
    final auth = trusted[peer];
    final session = req.headers.value('x-terminal-session');
    final publicKey = req.headers.value('x-terminal-key');
    if (platform != 'Windows' ||
        auth == null ||
        auth['peer']['platform'] != 'Android' ||
        auth['terminal'] != true) {
      throw const FormatException('请先在电脑的手机设备详情中开启「允许远程终端」');
    }
    if (req.method != 'GET' ||
        req.headers.value('upgrade') != _terminalProtocol ||
        req.headers.value('connection')?.toLowerCase() != 'upgrade' ||
        session == null ||
        !validId(session) ||
        publicKey == null ||
        !RegExp(r'^[A-Za-z0-9+/]{139}=$').hasMatch(publicKey)) {
      throw const FormatException('终端请求无效');
    }
    if (now - (_terminalStarts[peer] ?? 0) < 1000) {
      throw const FormatException('请稍后重新连接终端');
    }
    final value = _newTerminal(peer, session);
    _terminalStarts[peer] = now;
    try {
      // No user-controlled host, command or port. The helper binds one
      // loopback SSH connection and verifies the phone's ephemeral key.
      final result = await native('terminalStart', {
        'session': session,
        'publicKey': publicKey,
      });
      if (!identical(_terminal, value)) await _stopNativeTerminal(session);
      _checkTerminal(value);
      final port = result['port'], hostKey = result['fingerprint'];
      if (port is! int ||
          port < 1024 ||
          port > 65535 ||
          hostKey is! String ||
          !RegExp(r'^SHA256:[A-Za-z0-9+/]{43}$').hasMatch(hostKey)) {
        throw const FormatException('终端服务启动失败');
      }
      final local = value.local = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(seconds: 3),
      );
      _checkTerminal(value);
      final response = req.response..statusCode = HttpStatus.switchingProtocols;
      response.headers
        ..set('connection', 'Upgrade')
        ..set('upgrade', _terminalProtocol)
        ..set('x-terminal-host', hostKey);
      final remote = value.transport = await response.detachSocket();
      _checkTerminal(value);
      value.open = true;
      local.setOption(SocketOption.tcpNoDelay, true);
      await Future.any([local.addStream(remote), remote.addStream(local)]);
    } finally {
      value.local?.destroy();
      value.transport?.destroy();
      await _closeTerminal(value);
    }
  }
}
