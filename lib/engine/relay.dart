part of 'mesh.dart';

const _relayProtocol = 'syncdesk-relay-v1';
const _openingTimeout = Duration(seconds: 6);
const _maxChannels = 24;
const _maxReverse = 4;

// HttpClient does not wrap a socket supplied by connectionFactory in TLS.
Future<ConnectionTask<Socket>> _boundConnection(
  Uri uri,
  String binding,
  bool Function(X509Certificate) verify, {
  String? destination,
}) async {
  // Dart forwards the destination zone to connect(), but drops the source
  // zone for bind(). Android cannot bind a link-local address without it.
  // A scoped destination already pins the route to the selected interface.
  final task = destination != null && (Platform.isAndroid || Platform.isLinux)
      ? await Socket.startConnect(InternetAddress(destination), uri.port)
      : await Socket.startConnect(
          destination == null ? uri.host : InternetAddress(destination),
          uri.port,
          sourceAddress: InternetAddress(binding),
        );
  final secure = task.socket.then(
    (socket) => SecureSocket.secure(
      socket,
      host: uri.host,
      context: SecurityContext(withTrustedRoots: false),
      onBadCertificate: verify,
    ),
  );
  return ConnectionTask.fromSocket(secure, task.cancel);
}

// Socket.addStream propagates backpressure in each direction. Dropping a
// channel always tears down both halves, including its temporary TLS listener.
class _RelayPipe {
  _RelayPipe(
    this.source,
    this.target,
    this.left,
    this.right, {
    this.forwarding = false,
    this.listener,
  });
  final String source;
  final String target;
  final Socket left;
  final Socket right;
  final bool forwarding;
  final HttpServer? listener;
  bool _closed = false;
  void Function()? onClose;
  void close() {
    if (_closed) return;
    _closed = true;
    onClose?.call();
    left.destroy();
    right.destroy();
    unawaited(listener?.close(force: true));
  }

  Future<void> run() async {
    try {
      await Future.any([left.addStream(right), right.addStream(left)]);
    } catch (_) {
      // Peer disconnects, cancelled transfers and network changes end the pipe.
    } finally {
      close();
    }
  }
}

extension _MeshRelay on Mesh {
  bool _allowedAddress(String host) =>
      (testing
          ? InternetAddress.tryParse(host)?.isLoopback == true
          : privateIp(host) || _linkFor(host) != null) &&
      onBoundNetwork(host);

  bool _direct(String key) {
    final peer = peers[key];
    return active &&
        server != null &&
        trusted.containsKey(key) &&
        peer != null &&
        peer['online'] == true &&
        peer['reverse'] != true &&
        peer['via'] == null &&
        _allowedAddress(peer['host']) &&
        (testing || peer['port'] == servicePort);
  }

  bool _canRelay(String via, String target) =>
      _direct(via) && _adverts[via]?.contains(target) == true;

  void _closePipes(bool Function(_RelayPipe) matches) {
    for (final pipe in _tunnels.where(matches).toList()) {
      _tunnels.remove(pipe);
      pipe.close();
    }
  }

  void _openPipe(_RelayPipe channel) {
    _tunnels.add(channel);
    updateCadence();
    unawaited(
      channel.run().whenComplete(() {
        _tunnels.remove(channel);
      }),
    );
  }

  void _learnRoutes(String hub, dynamic list) {
    final allowed = <String>{};
    final previous = _adverts.remove(hub);
    if (list is List && _direct(hub)) {
      _adverts[hub] = allowed;
      for (final raw in list.take(128)) {
        if (raw is! Json) continue;
        final key = raw['id'];
        if (!validId(key) ||
            key == hub ||
            key == id ||
            !isSupportedPlatform(raw['platform'])) {
          continue;
        }
        allowed.add(key);
        _routePeer(hub, raw);
      }
    }
    if (previous == null) return;
    for (final key in previous.difference(allowed)) {
      final peer = peers[key];
      if (peer == null || peer['via'] != hub) continue;
      _cancelPending(key);
      _clients.remove(key)?.close(force: true);
      peer['online'] = false;
      if (!trusted.containsKey(key)) {
        peers.remove(key);
      } else if (!_checks.containsKey(key) && _alternate(key, {})) {
        unawaited(check(key));
      }
    }
  }

  void _routePeer(String hub, Json raw) {
    final key = raw['id'] as String;
    if (!_canRelay(hub, key)) return;
    final old = peers[key];
    if (old == null && peers.length >= 128) return;
    if (old != null && old['via'] != hub) {
      if (old['online'] == true || _checks.containsKey(key)) return;
      if (old['via'] == null && routes[key]?.isNotEmpty == true) return;
      _clients.remove(key)?.close(force: true);
    }
    _seen[key] = now;
    final host = peers[hub]!['host'];
    final port = peers[hub]!['port'];
    if (old != null &&
        old['via'] == hub &&
        old['host'] == host &&
        old['port'] == port) {
      return;
    }
    peers[key] = {
      'id': key,
      'name': cleanName(raw['name']),
      'platform': raw['platform'],
      'via': hub,
      'host': host,
      'port': port,
      'online': false,
    };
    if (trusted.containsKey(key)) unawaited(check(key));
  }

  // A separate, authenticated HTTPS upgrade on each hop. B neither learns
  // the A–C capability nor accepts a caller-supplied host or port.
  Future<Socket> _outer(String peer, String op, String other) async {
    if (!_direct(peer)) throw const FormatException('中继设备未直连');
    final endpointPeer = peers[peer]!;
    final url = endpoint(
      endpointPeer['host'],
      endpointPeer['port'],
      op,
      op == 'reverse' ? null : {op == 'relay' ? 'to' : 'from': other},
    );
    final request = await _client(peer).getUrl(url);
    request.followRedirects = false;
    request.headers
      ..set('connection', 'Upgrade')
      ..set('upgrade', _relayProtocol)
      ..set('x-peer', id)
      ..set('authorization', "Bearer ${trusted[peer]['token']}");
    final response = await request.close().timeout(_openingTimeout);
    if (response.statusCode != HttpStatus.switchingProtocols ||
        response.headers.value('upgrade') != _relayProtocol) {
      await response.drain<void>().timeout(_openingTimeout);
      throw const FormatException('对端不可用或中继未开启');
    }
    return response.detachSocket();
  }

  Future<void> _upgrade(
    HttpRequest request,
    String peer,
    String address,
  ) async {
    final forwarding = request.uri.path == '/relay';
    final other = request.uri.queryParameters[forwarding ? 'to' : 'from'];
    if (request.method != 'GET' ||
        request.headers.value('upgrade') != _relayProtocol ||
        request.headers.value('connection')?.toLowerCase() != 'upgrade' ||
        other == null ||
        !validId(other) ||
        other == id ||
        other == peer ||
        !_direct(peer) ||
        peers[peer]!['host'] != address ||
        _opening + _tunnels.length >= _maxChannels) {
      throw const FormatException('中继连接不可用');
    }
    final before = server;
    _opening++;
    Socket? right;
    HttpServer? listener;
    try {
      if (forwarding) {
        if (!relayEnabled || !_direct(other)) {
          throw const FormatException('中继已停用或对端未直连');
        }
        right = await _outer(other, 'relay-in', peer);
      } else {
        if (!_canRelay(peer, other)) await check(peer);
        if (!_canRelay(peer, other)) throw const FormatException('未认证的中继路由');
        // The temporary server accepts only the paired local connector. Its
        // requests carry the authenticated source ID and cannot open another hop.
        (listener, right) = await _innerServer(peer, other);
      }
      if (server != before ||
          !_direct(peer) ||
          (forwarding
              ? (!relayEnabled || !_direct(other))
              : !_canRelay(peer, other))) {
        throw const FormatException('中继连接已关闭');
      }
      final response = request.response
        ..statusCode = HttpStatus.switchingProtocols;
      response.headers
        ..set('connection', 'Upgrade')
        ..set('upgrade', _relayProtocol);
      final left = await response.detachSocket();
      final channel = _RelayPipe(
        peer,
        other,
        left,
        right,
        forwarding: forwarding,
        listener: listener,
      );
      right = null;
      listener = null;
      if (server != before ||
          !_direct(peer) ||
          (forwarding
              ? (!relayEnabled || !_direct(other))
              : !_canRelay(peer, other))) {
        channel.close();
      } else {
        _openPipe(channel);
      }
    } finally {
      _opening--;
      right?.destroy();
      await listener?.close(force: true);
    }
  }

  Future<ConnectionTask<Socket>> _relayConnection(
    String hub,
    String target, {
    Socket? reverse,
  }) async {
    final initial = server;
    bool allowed() =>
        server == initial &&
        (reverse != null
            ? active &&
                  _failedDirect.containsKey(target) &&
                  trusted.containsKey(target) &&
                  (peers[target]?['via'] == null) &&
                  _allowedAddress(peers[target]!['host'])
            : _canRelay(hub, target) && peers[target]?['via'] == hub);
    if (!allowed() || _opening + _tunnels.length >= _maxChannels) {
      throw const FormatException('未找到可用的中继路由');
    }
    bool cancelled = false;
    _RelayPipe? channel;
    Future<Socket> connect() async {
      _opening++;
      Socket? transport;
      Socket? socket;
      Socket? accepted;
      try {
        transport = reverse ?? await _outer(hub, 'relay', target);
        // dart:io requires a raw TCP socket for SecureSocket.secure. Connect
        // a private local pair, verify both ports, then stream only ciphertext.
        final local = InternetAddress.loopbackIPv4;
        final server = await ServerSocket.bind(local, 0);
        try {
          final connection = Socket.connect(
            local,
            server.port,
            timeout: _openingTimeout,
          );
          final pair = await Future.wait([
            server.first.timeout(_openingTimeout),
            connection,
          ], cleanUp: (Socket s) => s.destroy());
          accepted = pair.first;
          socket = pair.last;
          if (accepted.remotePort != socket.port ||
              accepted.port != socket.remotePort ||
              cancelled ||
              !allowed()) {
            throw const FormatException('中继连接已关闭');
          }
        } finally {
          await server.close();
        }
        if (reverse != null && _reverseCount(target) >= _maxReverse) {
          throw const FormatException('回连通道已满');
        }
        channel = _RelayPipe(hub, target, accepted, transport);
        _openPipe(channel!);
        transport = null;
        accepted = null;
        final secure = await SecureSocket.secure(
          socket,
          host: 'localhost',
          context: SecurityContext(withTrustedRoots: false),
          onBadCertificate: (cert) => fingerprint(cert.der) == target,
        ).timeout(_openingTimeout);
        socket = null;
        if (cancelled || !allowed() || channel!._closed) {
          secure.destroy();
          throw const FormatException('中继连接已关闭');
        }
        if (reverse != null) {
          channel!.onClose = () => _discardReverse(target, secure);
        }
        return secure;
      } catch (_) {
        channel?.close();
        rethrow;
      } finally {
        _opening--;
        transport?.destroy();
        socket?.destroy();
        accepted?.destroy();
      }
    }

    return ConnectionTask.fromSocket(connect(), () {
      cancelled = true;
      channel?.close();
    });
  }

  Future<(HttpServer, Socket)> _innerServer(String peer, String source) async {
    final local = InternetAddress.loopbackIPv4;
    final listener = await HttpServer.bindSecure(local, 0, tls);
    try {
      final socket = await Socket.connect(
        local,
        listener.port,
        timeout: _openingTimeout,
      );
      final permittedPort = socket.port;
      listener
        ..idleTimeout = const Duration(seconds: 20)
        ..listen((inner) {
          if (inner.connectionInfo?.remotePort != permittedPort) {
            inner.response.statusCode = 403;
            unawaited(inner.response.close());
            return;
          }
          unawaited(_receive(inner, via: peer, source: source));
        }, onError: (_) {});
      return (listener, socket);
    } catch (_) {
      await listener.close(force: true);
      rethrow;
    }
  }

  // A reverse channel is always one authenticated peer talking to itself
  // from the pipe's point of view. Neither endpoint may request forwarding.
  int _reverseCount(String key) =>
      _tunnels.where((p) => p.source == key && p.target == key).length;

  Future<void> _offerReverse(String peer) async {
    if (_offering.containsKey(peer)) return;
    final before = server;
    _offering[peer] = before;
    try {
      final total = _reverseCount(peer) == 0 ? 2 : 1;
      for (int i = 0; i < total; i++) {
        if (server != before ||
            !_direct(peer) ||
            _reverseCount(peer) >= _maxReverse ||
            _opening + _tunnels.length >= _maxChannels) {
          return;
        }
        _opening++;
        HttpServer? listener;
        Socket? local;
        Socket? outer;
        try {
          (listener, local) = await _innerServer(peer, peer);
          outer = await _outer(peer, 'reverse', peer);
          if (server != before || !_direct(peer)) return;
          _openPipe(_RelayPipe(peer, peer, outer, local, listener: listener));
          outer = null;
          local = null;
          listener = null;
        } finally {
          _opening--;
          outer?.destroy();
          local?.destroy();
          await listener?.close(force: true);
        }
      }
    } catch (_) {
      // The direct route may have recovered while this offer was in flight.
    } finally {
      if (_offering[peer] == before) _offering.remove(peer);
    }
  }

  Future<void> _acceptReverse(
    HttpRequest request,
    String key,
    String address,
  ) async {
    if (request.method != 'GET' ||
        request.uri.hasQuery ||
        request.headers.value('upgrade') != _relayProtocol ||
        request.headers.value('connection')?.toLowerCase() != 'upgrade' ||
        !needsReverse(key) ||
        peers[key]!['host'] != address ||
        _opening + _tunnels.length >= _maxChannels) {
      throw const FormatException('回连请求无效');
    }
    final before = server;
    final response = request.response
      ..statusCode = HttpStatus.switchingProtocols;
    response.headers
      ..set('connection', 'Upgrade')
      ..set('upgrade', _relayProtocol);
    final transport = await response.detachSocket();
    if (server != before || !needsReverse(key)) {
      transport.destroy();
      return;
    }
    try {
      final task = await _relayConnection(key, key, reverse: transport);
      final socket = await task.socket;
      if (server != before ||
          !_failedDirect.containsKey(key) ||
          !trusted.containsKey(key) ||
          (_reverseWaiting[key]?.isNotEmpty != true &&
              (_reverseIdle[key]?.length ?? 0) >= 2)) {
        socket.destroy();
        return;
      }
      final peer = peers[key]!;
      final first = peer['reverse'] != true;
      if (first) {
        peer['reverse'] = true;
        _clients.remove(key)?.close(force: false);
      }
      final waiting = _reverseWaiting[key];
      if (waiting != null && waiting.isNotEmpty) {
        waiting.removeAt(0).complete(socket);
      } else {
        (_reverseIdle[key] ??= {})[socket] = Timer(
          const Duration(seconds: 14),
          () => _discardReverse(key, socket),
        );
      }
      if (first || peer['online'] != true) unawaited(check(key));
    } catch (_) {
      transport.destroy();
    }
  }

  void _discardReverse(String key, Socket socket) {
    final idle = _reverseIdle[key];
    final timer = idle?.remove(socket);
    if (timer == null) return;
    timer.cancel();
    socket.destroy();
    if (idle!.isEmpty) _reverseIdle.remove(key);
  }

  Future<ConnectionTask<Socket>> _nextReverse(String key) async {
    if (!active ||
        !trusted.containsKey(key) ||
        peers[key]?['reverse'] != true ||
        !_allowedAddress(peers[key]!['host'])) {
      throw const FormatException('回连不可用');
    }
    final idle = _reverseIdle[key];
    if (idle != null && idle.isNotEmpty) {
      final socket = idle.keys.first;
      idle.remove(socket)!.cancel();
      if (idle.isEmpty) _reverseIdle.remove(key);
      return ConnectionTask.fromSocket(Future.value(socket), socket.destroy);
    }
    final queue = _reverseWaiting[key] ??= [];
    final next = Completer<Socket>();
    queue.add(next);
    void cancel() {
      if (queue.remove(next) && !next.isCompleted) {
        next.completeError(const SocketException('回连已取消'));
      }
    }

    final timeout = Timer(_openingTimeout, cancel);
    return ConnectionTask.fromSocket(
      next.future.whenComplete(timeout.cancel),
      cancel,
    );
  }

  void _resetReverse(String key) {
    _failedDirect.remove(key);
    _reverseControl.remove(key)?.close(force: true);
    if (peers[key]?.remove('reverse') == true) {
      _clients.remove(key)?.close(force: false);
    }
    final idle = _reverseIdle.remove(key);
    idle?.forEach((socket, timer) {
      timer.cancel();
      socket.destroy();
    });
    for (final entry in _reverseWaiting.remove(key) ?? <Completer<Socket>>[]) {
      if (!entry.isCompleted) {
        entry.completeError(const SocketException('回连已取消'));
      }
    }
  }

  // Keep active streams alive while moving future requests back to direct
  // sockets. An advertisement alone is never enough to replace a working path.
  Future<void> _tryDirect(String key, String host, int port) {
    if (!_allowedAddress(host) || (!testing && port != servicePort)) {
      return Future.value();
    }
    final previous = _probingDirect[key];
    if (previous != null) return previous;
    late final Future<void> probe;
    probe = _verifyDirect(key, host, port).whenComplete(() {
      if (identical(_probingDirect[key], probe)) _probingDirect.remove(key);
    });
    return _probingDirect[key] = probe;
  }

  Future<void> _verifyDirect(String key, String host, int port) async {
    final peer = peers[key];
    final generation = _generation;
    final candidateUsb = _usbLocal(host);
    if (candidateUsb == null &&
        peer?['reverse'] == true &&
        _usbLocal(peer?['host']) != null) {
      return;
    }
    final client = _newClient(key, target: host);
    _probes.add(client);
    if (peer?['reverse'] == true || peer?['via'] != null) {
      _failedDirect[key] = now;
    }
    try {
      final req = await client.getUrl(endpoint(host, port, 'status'));
      if (_generation != generation || !identical(peers[key], peer)) {
        req.done.ignore();
        req.abort();
        return;
      }
      req.followRedirects = false;
      req.headers
        ..set('x-peer', id)
        ..set('authorization', "Bearer ${trusted[key]['token']}");
      final res = await req.close().timeout(_openingTimeout);
      if (res.statusCode != 200) return;
      final stats = await body(res).timeout(_openingTimeout);
      final usb = peer != null && _preferUsb(peer, host);
      if (active &&
          generation == _generation &&
          identical(peers[key], peer) &&
          candidateUsb == _usbLocal(host) &&
          (usb || peer?['reverse'] == true || peer?['via'] != null) &&
          _allowedAddress(host)) {
        if (usb) {
          // A successful pinned probe is the hand-off barrier. Interrupt
          // existing streams only for this peer so their Range retries move
          // to the verified cable. Failed probes leave Wi-Fi intact.
          _cancelPending(key);
          _clients.remove(key)?.close(force: true);
        }
        _resetReverse(key);
        _clients.remove(key)?.close(force: false);
        final direct = peers[key] = {...peer!, 'host': host, 'port': port}
          ..remove('via')
          ..remove('reverse');
        await _recordStatus(key, direct, stats);
      }
    } catch (_) {
      // No authenticated direct path yet. Keep the current route usable.
    } finally {
      client.close(force: true);
      _probes.remove(client);
    }
  }
}
