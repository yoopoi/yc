part of 'mesh.dart';

// The discovery port and individual UDP senders can fail independently of
// the HTTPS listener. Never drop a transfer just to repair discovery.
extension _DiscoveryRecovery on Mesh {
  void _resetDiscoveryRetry() {
    _discoveryRetry?.cancel();
    _discoveryRetry = null;
    _discoveryFailures = 0;
    _discoveryWarning = null;
  }

  void _retryDiscovery() {
    if (!active || server == null) return;
    final channel = _discovery;
    if (channel == null) {
      _discoveryWarning = '无法监听 UDP 端口 $discoveryPort，正在重试。仍可通过 IP 地址连接。';
    } else {
      final missing = addresses.where((ip) => !channel.senders.containsKey(ip));
      if (missing.isEmpty) {
        _resetDiscoveryRetry();
        return;
      }
      _discoveryWarning = '网卡 ${missing.take(3).join('、')} 暂时无法广播，正在重试。';
    }
    if (_discoveryRetry != null) return;
    final delay = min(30, 1 << min(_discoveryFailures++, 5));
    _discoveryRetry = Timer(Duration(seconds: delay), () {
      _discoveryRetry = null;
      if (active && server != null) unawaited(refresh());
    });
  }

  void _lostSocket(LanDiscovery source, String? local) {
    if (source != _discovery) return;
    if (local == null) {
      _discovery = null;
      source.close();
    }
    _retryDiscovery();
  }

  Future<void> _ensureDiscovery(bool Function() current, bool immediate) async {
    if (_discoveryRetry != null && !immediate) return;
    _discoveryRetry?.cancel();
    _discoveryRetry = null;
    if (_discovery == null) {
      RawDatagramSocket? receiver;
      try {
        receiver = await bindDiscoverySocket(null);
        if (!current()) return;
        _discovery = LanDiscovery(
          receiver: receiver,
          senders: {},
          networks: networks.where((c) => addresses.contains(c['ip'])).toList(),
          hello: () => hello,
          onPeer: notice,
          needsLink: (key) =>
              (trusted.containsKey(key) || _removals.containsKey(key)) &&
              peers[key]?['online'] != true,
          linkAddresses: {
            for (final link in _linkServers.entries)
              link.key: link.value.address.address,
          },
          onReturnPath: (data, ip, local) =>
              unawaited(_confirmLink(data, ip, local)),
          allowAddress: _allowedAddress,
          onSocketLost: _lostSocket,
          targetPort: testing ? receiver.port : discoveryPort,
        );
        receiver = null;
      } on Exception {
        if (current()) _retryDiscovery();
        return;
      } finally {
        receiver?.close();
      }
    }
    final channel = _discovery!;
    channel._ensureLinks(immediate);
    for (final ip in addresses.toSet()) {
      if (channel.senders.containsKey(ip)) continue;
      RawDatagramSocket? sender;
      try {
        sender = await bindDiscoverySocket(ip);
        if (!current() || channel != _discovery) return;
        sender.broadcastEnabled = true;
        channel._listen(sender, ip);
        channel.senders[ip] = sender;
        sender = null;
      } on Exception {
        // Keep healthy senders and their live unicast challenges.
      } finally {
        sender?.close();
      }
      if (!current() || channel != _discovery) return;
    }
    _retryDiscovery();
  }
}

/// A gateway may forward broadcasts in just one direction. Send an answer
/// from the discovery port back to the actual interface and port that asked.
/// This exchanges public device hints only. Pairing and TLS remain separate.
class LanDiscovery {
  LanDiscovery({
    required this.receiver,
    required this.senders,
    required this.networks,
    required this.hello,
    required this.onPeer,
    required this.allowAddress,
    this.linkAddresses = const {},
    this.onReturnPath,
    this.needsLink,
    this.onSocketLost,
    this.targetPort = discoveryPort,
  }) {
    _listen(receiver, null);
    for (final entry in senders.entries) {
      _listen(entry.value, entry.key);
    }
    _ensureLinks(false);
  }

  final RawDatagramSocket receiver;
  final Map<String, RawDatagramSocket> senders;
  final List<Json> networks;
  final Json Function() hello;
  final void Function(Json, String) onPeer;
  final bool Function(String) allowAddress;
  final Map<String, String> linkAddresses;
  final void Function(Json, String, String)? onReturnPath;
  final bool Function(String)? needsLink;
  final void Function(LanDiscovery, String?)? onSocketLost;
  final int targetPort;
  final _pending = <String, (String, int)>{};
  final _challenges = <String, (String, int)>{};
  final _confirmed = <(String, String), int>{};
  final _fallbacks = <(String, String), int>{};
  final _answered = <String, int>{};
  final _notified = <(String, String), int>{};
  final _returnTimers = <Timer>{};
  final _clock = Stopwatch()..start();
  bool _closed = false;
  // Device discovery on the local link only. UDP and HTTPS can use the
  // same service number. Each multicast socket selects one outbound adapter.
  static final _group = InternetAddress('ff12::5359:4e43');
  RawDatagramSocket? _receiver6;
  final _senders6 = <String, RawDatagramSocket>{};
  final _zones = <int, String>{};
  bool _startingLinks = false;
  int _nextLinkTry = 0;
  int _linkFailures = 0;

  static Future<RawDatagramSocket> bindLinkSender(int zone) async {
    if (zone <= 0) throw ArgumentError.value(zone, 'zone');
    // Dart's UDP bind and send pass only the raw address to the OS, losing
    // the scope in fe80::…%zone and ff12::…%zone. Pin the socket instead.
    final sender = await RawDatagramSocket.bind(InternetAddress.anyIPv6, 0);
    try {
      sender.setRawOption(
        RawSocketOption.fromInt(
          RawSocketOption.levelIPv6,
          RawSocketOption.IPv6MulticastInterface,
          zone,
        ),
      );
      sender.readEventsEnabled = false;
      sender.writeEventsEnabled = false;
      return sender;
    } catch (_) {
      sender.close();
      rethrow;
    }
  }

  /// UDP can supply candidates for pinned TLS challenges, never a peer.
  /// A missing source scope permits trying only our joined, bound interfaces.
  static Iterable<(Json, String, String)> linkProbes(
    Datagram packet, {
    required String self,
    required Map<int, String> joined,
    required Map<String, String> linkAddresses,
    required bool Function(String) allowAddress,
  }) sync* {
    final source = packet.address;
    if (packet.data.length > 1024 ||
        source.type != InternetAddressType.IPv6 ||
        !source.isLinkLocal ||
        (source.rawAddress[1] & 0xc0) != 0x80) {
      return;
    }
    final parts = source.address.split('%');
    final scope = parts.length == 2 ? int.tryParse(parts.last) : null;
    if (parts.length != 1 && !joined.containsKey(scope)) return;
    final Object? data;
    try {
      data = jsonDecode(utf8.decode(packet.data));
    } on FormatException {
      return;
    }
    if (data is! Json ||
        data['syncdesk'] != 1 ||
        data['port'] != servicePort ||
        !validId(data['id']) ||
        !validId(data['ask']) ||
        data.containsKey('reply') ||
        !isSupportedPlatform(data['platform']) ||
        data['id'] == self) {
      return;
    }
    for (final entry in joined.entries) {
      final zone = entry.key;
      if (scope != null && scope != zone) continue;
      final local = entry.value;
      final link = linkAddresses[local];
      if (link == null ||
          scopedLinkAddress(link.split('%').first, zone) != link) {
        continue;
      }
      final host = scopedLinkAddress(parts.first, zone);
      if (host == null ||
          host == link ||
          scopedLinkAddress(data['link6'], zone) != host ||
          !allowAddress(host)) {
        continue;
      }
      yield (data, host, local);
    }
  }

  bool get _missingLink => linkAddresses.values.any((address) {
    final zone = int.tryParse(address.split('%').last);
    return zone != null && zone > 0 && !_zones.containsKey(zone);
  });

  // IPv6 is optional. Retry only missing multicast memberships on a normal
  // heartbeat, without waking the device separately or replacing IPv4.
  void _ensureLinks(bool immediate) {
    if (_closed ||
        _startingLinks ||
        targetPort != discoveryPort ||
        !immediate && _clock.elapsedMilliseconds < _nextLinkTry ||
        !_missingLink) {
      return;
    }
    _startingLinks = true;
    unawaited(_startLinks());
  }

  void _listen6(RawDatagramSocket socket) {
    void lost() {
      if (_receiver6 == socket) _closeLinks();
    }

    socket.listen(
      (event) {
        if (_closed || _receiver6 != socket) return;
        if (event == RawSocketEvent.closed ||
            event == RawSocketEvent.readClosed) {
          lost();
          return;
        }
        if (event != RawSocketEvent.read) return;
        final Datagram? packet;
        try {
          packet = socket.receive();
        } on SocketException {
          lost();
          return;
        }
        if (packet == null) return;
        for (final (data, host, local) in linkProbes(
          packet,
          self: hello()['id'],
          joined: _zones,
          linkAddresses: linkAddresses,
          allowAddress: allowAddress,
        )) {
          if (_allowOnce(
            _fallbacks,
            (host, data['id'] as String),
            _clock.elapsedMilliseconds,
            6000,
          )) {
            onReturnPath?.call(data, host, local);
          }
        }
      },
      onError: (_) => lost(),
      onDone: lost,
    );
  }

  Future<void> _startLinks() async {
    try {
      final interfaces = await NetworkInterface.list(includeLinkLocal: true);
      if (_closed) return;
      final socket =
          _receiver6 ??
          await RawDatagramSocket.bind(InternetAddress.anyIPv6, servicePort);
      if (_closed) {
        socket.close();
        return;
      }
      if (_receiver6 == null) {
        _receiver6 = socket;
        _listen6(socket);
      }
      var added = false;
      for (final e in linkAddresses.entries) {
        final zone = int.tryParse(e.value.split('%').last);
        if (zone == null || zone <= 0 || _zones.containsKey(zone)) continue;
        final nic = interfaces.where((n) => n.index == zone).firstOrNull;
        if (nic == null ||
            !nic.addresses.any((a) => a.address == e.key) ||
            !nic.addresses.any(
              (a) =>
                  scopedLinkAddress(a.address.split('%').first, zone) ==
                  e.value,
            )) {
          continue;
        }
        RawDatagramSocket? sender;
        try {
          sender = await bindLinkSender(zone);
          if (_closed || _receiver6 != socket) return;
          final channel = sender;
          void lost() {
            if (_closed || _senders6[e.key] != channel) return;
            _zones.remove(zone);
            _senders6.remove(e.key);
            channel.close();
            try {
              socket.leaveMulticast(_group, nic);
            } on Object {
              // The interface may have just disappeared.
            }
          }

          channel.listen((_) {}, onError: (_) => lost(), onDone: lost);
          socket.joinMulticast(_group, nic);
          _zones[zone] = e.key;
          _senders6[e.key] = channel;
          added = true;
          sender = null;
        } on Object {
          // A failing interface must not disable the other adapters.
        } finally {
          sender?.close();
        }
      }
      if (added && !_closed && _senders6.isNotEmpty) broadcast();
    } on Object {
      // The ordinary IPv4 discovery channel remains usable without multicast.
    } finally {
      _startingLinks = false;
      if (_zones.isEmpty) _closeLinks();
      if (_missingLink) {
        final seconds = min(60, 3 << min(_linkFailures++, 5));
        _nextLinkTry = _clock.elapsedMilliseconds + seconds * 1000;
      } else {
        _linkFailures = _nextLinkTry = 0;
      }
    }
  }

  void _closeLinks() {
    final socket = _receiver6;
    _receiver6 = null;
    final senders = _senders6.values.toList();
    _senders6.clear();
    _zones.clear();
    socket?.close();
    for (final channel in senders) {
      channel.close();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    for (final timer in _returnTimers) {
      timer.cancel();
    }
    _returnTimers.clear();
    receiver.close();
    _closeLinks();
    for (final sender in senders.values) {
      sender.close();
    }
    _pending.clear();
    _challenges.clear();
    _confirmed.clear();
    _fallbacks.clear();
    _answered.clear();
    _notified.clear();
  }

  void broadcast() {
    if (_closed) return;
    final identity = hello();
    for (final card in networks) {
      final String ip = card['ip'], mask = card['mask'];
      final socket = senders[ip];
      final linkChannel = _senders6[ip];
      if (socket == null && linkChannel == null) continue;
      final nonce = randomKey();
      final time = _clock.elapsedMilliseconds;
      _pending[ip] = (nonce, time);
      _challenges.removeWhere((_, entry) => time - entry.$2 > 6000);
      if (_challenges.length >= 128) _challenges.remove(_challenges.keys.first);
      _challenges[nonce] = (ip, time);
      final payload = utf8.encode(
        jsonEncode({
          'syncdesk': 1, ...identity, 'ask': nonce,
          // A zone number is meaningful only on the machine that owns it.
          if (linkAddresses[ip] case final link?)
            'link6': link.split('%').first,
        }),
      );
      if (linkChannel != null) {
        try {
          linkChannel.send(payload, _group, servicePort);
        } on SocketException {
          // The adapter may already be down between refreshes.
        }
      }
      if (socket == null) continue;
      final target = Mesh.networkValue(ip, mask, broadcast: true);
      for (final address in {
        target,
        if (mask != '255.255.255.255') '255.255.255.255',
      }) {
        try {
          socket.send(payload, InternetAddress(address), targetPort);
        } on SocketException {
          // Failure on one network must not suppress another interface.
        }
      }
    }
  }

  bool acceptsReturn(String local, Object? nonce) {
    final sent = _challenges[nonce];
    return !_closed &&
        sent != null &&
        sent.$1 == local &&
        _clock.elapsedMilliseconds - sent.$2 <= 6000;
  }

  void _scheduleReturn(Json data, String ip, int time) {
    if (onReturnPath == null || data['link6'] is! String) return;
    final peer = (ip, data['id'] as String);
    if (!_allowOnce(_fallbacks, peer, time, 10000)) return;
    // If our own UDP request was answered, the normal path already works.
    late final Timer timer;
    timer = Timer(const Duration(milliseconds: 450), () {
      _returnTimers.remove(timer);
      if (_closed ||
          needsLink?.call(peer.$2) != true &&
              _confirmed.containsKey(peer) &&
              _clock.elapsedMilliseconds - _confirmed[peer]! < 12000) {
        return;
      }
      for (final local in linkAddresses.keys) {
        if (_sameNetwork(ip, local)) onReturnPath!(data, ip, local);
      }
    });
    _returnTimers.add(timer);
  }

  void _listen(RawDatagramSocket socket, String? local) {
    var failed = false;
    void lost() {
      if (_closed || failed || onSocketLost == null) return;
      failed = true;
      if (local != null) {
        if (senders[local] != socket) return;
        senders.remove(local);
        _pending.remove(local);
        socket.close();
      }
      onSocketLost!(this, local);
    }

    socket.listen(
      (event) {
        if (event == RawSocketEvent.closed ||
            event == RawSocketEvent.readClosed) {
          lost();
          return;
        }
        if (_closed || event != RawSocketEvent.read) return;
        try {
          final packet = socket.receive();
          if (packet == null || packet.data.length > 1024) return;
          final ip = packet.address.address;
          if (!allowAddress(ip)) return;
          final data = jsonDecode(utf8.decode(packet.data));
          if (data is! Json ||
              data['syncdesk'] != 1 ||
              data['port'] != servicePort ||
              !validId(data['id']) ||
              !isSupportedPlatform(data['platform'])) {
            return;
          }
          final identity = hello();
          final String key = data['id'];
          if (key == identity['id']) return;
          final time = _clock.elapsedMilliseconds;
          if (local != null) {
            // Never process requests on an ephemeral socket or reply to replies.
            final sent = _pending[local];
            if (packet.port != targetPort ||
                sent == null ||
                time - sent.$2 > 5000 ||
                data['reply'] != sent.$1 ||
                data.containsKey('ask') ||
                !_sameNetwork(ip, local)) {
              return;
            }
            _confirmed.removeWhere((_, stamp) => time - stamp >= 12000);
            if (_confirmed.length < 128) _confirmed[(ip, key)] = time;
          } else {
            if (data.containsKey('reply')) return;
            final ask = data['ask'];
            if (data.containsKey('ask') && !validId(ask)) return;
            // Versions through 0.2.7 only listen on the fixed discovery port.
            final port = ask == null ? targetPort : packet.port;
            if (port >= 1024 &&
                _sameNetwork(ip, null) &&
                _allowOnce(_answered, ip, time, 1500)) {
              if (ask != null) _scheduleReturn(data, ip, time);
              final response = utf8.encode(
                jsonEncode({'syncdesk': 1, ...identity, 'reply': ask ?? true}),
              );
              try {
                receiver.send(response, packet.address, port);
              } on SocketException {
                // The original announcement is useful even if the reply failed.
              }
            }
          }
          if (_allowOnce(_notified, (ip, key), time, 900)) onPeer(data, ip);
        } on FormatException {
          // Ignore malformed UDP traffic.
        } on SocketException {
          lost();
        }
      },
      onError: (_) => lost(),
      onDone: lost,
    );
  }

  bool _sameNetwork(String peer, String? local) => networks.any((card) {
    final String ip = card['ip'], mask = card['mask'];
    if (local != null && local != ip) return false;
    if (Mesh.networkValue(ip, mask) != Mesh.networkValue(peer, mask)) {
      return false;
    }
    return mask == '255.255.255.255' ||
        mask == '255.255.255.254' ||
        peer != Mesh.networkValue(ip, mask, broadcast: true) &&
            peer != Mesh.networkValue(ip, mask);
  });

  // Coalesce directed + limited broadcasts and their unicast confirmations.
  // Bound memory and response volume even on a very busy LAN.
  bool _allowOnce<K>(Map<K, int> recent, K key, int time, int interval) {
    recent.removeWhere((_, stamp) => time - stamp >= interval);
    if (recent.containsKey(key) || recent.length >= 128) return false;
    recent[key] = time;
    return true;
  }
}
