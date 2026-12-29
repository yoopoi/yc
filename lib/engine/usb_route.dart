part of 'mesh.dart';

String _networkStamp(
  List<Json> cards, {
  String? source,
  Set<String> skip = const {},
}) => ([
  for (final card in cards)
    if ((source == null || card['ip'] == source) && !skip.contains(card['ip']))
      jsonEncode([card['name'], card['ip'], card['mask'], card['link6']]),
]..sort()).join(',');

// Interface classification comes exclusively from the local operating system.
// Do not infer USB from an advertised name, a private address or route metrics.
extension _UsbRoute on Mesh {
  Future<Set<String>> _detectUsb(List<String> addresses) async {
    if (wired || adapter != null || addresses.isEmpty) return {};
    try {
      final selected = await native('usb', {}) as List?;
      return addresses.where((ip) => selected?.contains(ip) == true).toSet();
    } on Object {
      // A missing native implementation must not disable automatic networking.
      return _usbLocals.where(addresses.contains).toSet();
    }
  }

  String? _usbLocal(String? host) {
    if (host == null || _usbLocals.isEmpty) return null;
    if (host.contains(':')) {
      // On Android the scoped listener may close before the USB removal
      // callback. Keep using the previous inventory to identify that route.
      final zone = host.split('%');
      if (zone.length != 2 || int.tryParse(zone.last) == null) return null;
      for (final card in networks) {
        final String? local = card['link6'];
        if (_usbLocals.contains(card['ip']) &&
            local != null &&
            local.split('%').last == zone.last &&
            local != host) {
          return card['ip'];
        }
      }
      return null;
    }
    for (final card in networks) {
      final String ip = card['ip'], mask = card['mask'];
      if (!_usbLocals.contains(ip) || mask == '0.0.0.0' || ip == host) continue;
      if (Mesh.networkValue(ip, mask) == Mesh.networkValue(host, mask)) {
        return ip;
      }
    }
    return null;
  }

  bool _preferUsb(Json peer, String host) =>
      _usbLocal(host) != null &&
      (peer['via'] != null ||
          peer['reverse'] == true ||
          _usbLocal(peer['host']) == null);

  bool _usbOnlyChange(List<Json> cards, Set<String> locals) {
    if (binding != null ||
        wired ||
        adapter != null ||
        (_usbLocals.isEmpty && locals.isEmpty)) {
      return false;
    }
    final base = _networkStamp(networks, skip: _usbLocals);
    return base.isNotEmpty && base == _networkStamp(cards, skip: locals);
  }

  // Auto mode's wildcard HTTPS listener can continue serving other devices
  // while a USB adapter appears or vanishes. Only rebuild UDP membership and
  // the affected scoped IPv6 listeners.
  Future<void> _refreshUsb(
    List<Json> cards,
    Set<String> locals,
    List<String> ips,
    String signature,
    bool Function() current,
  ) async {
    final removed = _usbLocals.difference(locals);
    final lost = [
      for (final entry in peers.entries)
        if (entry.value['via'] == null &&
            removed.contains(_usbLocal(entry.value['host'])))
          entry.key,
    ];
    _resetDiscoveryRetry();
    _discovery?.close();
    _discovery = null;
    final closing = <Future<void>>[];
    for (final ip in _usbLocals) {
      final link = _linkServers[ip];
      if (link == null ||
          cards.any(
            (card) => card['ip'] == ip && card['link6'] == link.address,
          )) {
        continue;
      }
      _linkServers.remove(ip);
      closing.add(link.server.close(force: true));
    }
    _networkSignature = signature;
    networks = cards;
    _usbLocals = locals;
    addresses = ips;
    for (final key in lost) {
      final peer = peers[key]!;
      _cancelPending(key);
      _clients.remove(key)?.close(force: true);
      _resetReverse(key);
      routes[key]?.remove(peer['host']);
      _directPorts[key]?.remove(peer['host']);
      _lastDirect.remove(key);
      final fallback = _beforeUsb.remove(key);
      peers[key] = {...peer, 'online': false};
      if (fallback != null && _allowedAddress(fallback.$1)) {
        peers[key]!.addAll({'host': fallback.$1, 'port': fallback.$2});
      } else {
        _alternate(key, {
          (null, peer['host'] as String, peer['port'] as int, false),
        });
      }
    }
    await Future.wait(closing);
    if (!current()) return;
    if (!testing) {
      await _listenOnLinks(
        cards.where((c) => !_linkServers.containsKey(c['ip'])).toList(),
        current,
      );
    }
    if (!current()) return;
    for (final key in lost) {
      unawaited(check(key));
    }
  }
}
