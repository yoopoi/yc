part of 'mesh.dart';

/// IPv4 can still carry broadcasts when a Wi-Fi access point drops ARP.
/// Link-local IPv6 stays on that same adapter. Never trust a remote zone ID.
String? scopedLinkAddress(Object? address, int index) {
  if (index <= 0 ||
      address is! String ||
      address.length > 45 ||
      address.contains('%') ||
      !address.contains(':')) {
    return null;
  }
  final parsed = InternetAddress.tryParse(address);
  if (parsed == null ||
      parsed.type != InternetAddressType.IPv6 ||
      !parsed.isLinkLocal ||
      parsed.rawAddress[0] != 0xfe ||
      (parsed.rawAddress[1] & 0xc0) != 0x80) {
    return null;
  }
  return '${InternetAddress.fromRawAddress(parsed.rawAddress).address}%$index';
}

// Only call with an authenticated /status result or a previously trusted peer.
// A relay's address belongs to the hub, not to the target behind it.
String? directLinkAddress(Json peer) {
  final host = peer['host'];
  if (peer['via'] != null ||
      peer['reverse'] == true ||
      peer['port'] != servicePort ||
      host is! String) {
    return null;
  }
  return scopedLinkAddress(host.split('%').first, 1)?.split('%').first;
}

String? _directIPv4(Json peer) {
  final host = peer['host'];
  if (peer['via'] != null ||
      peer['reverse'] == true ||
      peer['port'] != servicePort ||
      host is! String ||
      !privateIp(host)) {
    return null;
  }
  return host;
}

/// Keep a known IPv4 endpoint when a link-local or relay route takes over.
String? trustedIPv4(Object? record) {
  if (record is! Json || !validId(record['token'])) return null;
  final saved = record['peer'];
  if (saved is! Json) return null;
  final old = record['lastIPv4'];
  return _directIPv4(saved) ?? (old is String && privateIp(old) ? old : null);
}

/// Only consult the local OS cache for the exact, previously paired address.
/// A result can be stale or incorrect. It is never used as proof of identity.
Iterable<String> cachedLinkCandidates(
  String ipv4,
  Iterable<Json> networks,
  Map<String, String> boundLinks,
  String? Function(String, int) lookup,
) sync* {
  if (!privateIp(ipv4) || boundLinks.containsKey(ipv4)) return;
  for (final card in networks) {
    final ip = card['ip'] as String;
    final mask = card['mask'] as String;
    final local = boundLinks[ip];
    if (local == null ||
        Mesh.networkValue(ip, mask) != Mesh.networkValue(ipv4, mask) ||
        ipv4 == Mesh.networkValue(ip, mask, broadcast: true) ||
        ipv4 == Mesh.networkValue(ip, mask)) {
      continue;
    }
    final parts = local.split('%');
    final zone = parts.length == 2 ? int.tryParse(parts.last) : null;
    if (zone == null || scopedLinkAddress(parts.first, zone) != local) continue;
    final host = scopedLinkAddress(lookup(ipv4, zone), zone);
    if (host != null && !boundLinks.containsValue(host)) yield host;
  }
}

/// Resolve a trusted peer's last direct link against live bound interfaces.
/// A saved zone is just a preference. It cannot authorize an unbound NIC.
List<String> trustedLinkCandidates(Json record, Iterable<String> boundLinks) {
  final saved = record['peer'];
  if (saved is! Json || !validId(record['token'])) return [];
  final address = record['lastLink6'] ?? directLinkAddress(saved);
  if (address is! String) return [];
  final locals = boundLinks.toSet();
  final candidates = <String>{};
  for (final local in locals) {
    final parts = local.split('%');
    if (parts.length != 2) continue;
    final index = int.tryParse(parts.last);
    if (index == null || scopedLinkAddress(parts.first, index) != local) {
      continue;
    }
    final host = scopedLinkAddress(address, index);
    if (host != null && !locals.contains(host)) candidates.add(host);
  }
  final previous = saved['host'];
  return [
    if (previous is String && candidates.remove(previous)) previous,
    ...candidates,
  ];
}

Future<void> _attachLinkAddresses(List<Json> cards) async {
  try {
    final interfaces = await NetworkInterface.list(includeLinkLocal: true);
    for (final adapter in interfaces) {
      final link = adapter.addresses
          .where((a) => a.type == InternetAddressType.IPv6 && a.isLinkLocal)
          .firstOrNull;
      if (link == null) continue;
      final local = scopedLinkAddress(
        link.address.split('%').first,
        adapter.index,
      );
      if (local == null) continue;
      for (final card in cards) {
        if (adapter.addresses.any((a) => a.address == card['ip'])) {
          card['link6'] = local;
        }
      }
    }
  } on SocketException {
    // Devices without IPv6 retain their regular IPv4 discovery sockets.
  }
}

extension _LinkLocal on Mesh {
  Iterable<String> _windowsHints(String ip) =>
      cachedLinkCandidates(ip, networks, {
        for (final entry in _linkServers.entries)
          if (addresses.contains(entry.key)) entry.key: entry.value.address,
      }, windowsLinkHint);

  List<String> _savedLinks(String key) {
    final record = trusted[key];
    if (!active || server == null || record is! Json || _linkServers.isEmpty) {
      return [];
    }
    return trustedLinkCandidates(record, [
      for (final entry in _linkServers.entries)
        if (addresses.contains(entry.key)) entry.value.address,
    ]);
  }

  ({HttpServer server, String address})? _linkFor(String host) {
    final zone = host.indexOf('%');
    if (zone <= 0) return null;
    final index = int.tryParse(host.substring(zone + 1));
    if (index == null ||
        scopedLinkAddress(host.substring(0, zone), index) != host) {
      return null;
    }
    return _linkServers.values
        .where(
          (listener) =>
              listener.address.endsWith('%$index') && listener.address != host,
        )
        .firstOrNull;
  }

  String _remoteLink(InternetAddress remote, String local) {
    final listener = _linkServers[local];
    if (listener == null) throw const FormatException('连接已变更');
    final index = int.parse(listener.address.split('%').last);
    final host = scopedLinkAddress(remote.address.split('%').first, index);
    if (host == null) throw const FormatException('来源地址不可用');
    return host;
  }

  Future<void> _listenOnLinks(List<Json> cards, bool Function() current) async {
    for (final card in cards) {
      final ip = card['ip'] as String;
      final address = card['link6'] as String?;
      if (address == null || !addresses.contains(ip)) continue;
      try {
        final listener = await HttpServer.bindSecure(
          InternetAddress(address),
          port,
          tls,
          v6Only: true,
        );
        if (!current()) {
          await listener.close(force: true);
          return;
        }
        _linkServers[ip] = (server: listener, address: address);
        listener.idleTimeout = const Duration(seconds: 20);
        listener.listen(
          (q) => _receive(q, link: ip),
          onError: (_) {},
          onDone: () {
            // Ignore intentional teardown and callbacks from a previous binding.
            if (!identical(_linkServers[ip]?.server, listener)) return;
            _linkServers.remove(ip);
            // A fast rejoin can give us exactly the same addresses and zone.
            _networkSignature = null;
            networkChanged();
          },
        );
      } on SocketException {
        // One disabled or disappearing interface must not affect the others.
      } on ArgumentError {
        // Some systems report a link address without a usable zone.
      }
    }
  }

  Future<void> _confirmLink(Json announcement, String ip, String local) async {
    final listener = _linkServers[local];
    final key = announcement['id'] as String;
    if (listener == null ||
        !active ||
        !_allowedAddress(ip) ||
        (peers[key]?['online'] == true &&
            (!_usbLocals.contains(local) ||
                _usbLocal(peers[key]?['host']) != null)) ||
        _linkProbes.length >= 4) {
      return;
    }
    final index = int.tryParse(listener.address.split('%').last);
    if (index == null) return;
    final host = scopedLinkAddress(announcement['link6'], index);
    if (host == null || _linkFor(host) != listener || !_linkProbes.add(host)) {
      return;
    }
    final generation = _generation;
    final client = _newClient(key, target: host);
    _probes.add(client);
    try {
      // A fresh pinned connection carries no pairing token or user content.
      // Both sides record actual socket endpoints, never payload-supplied IPs.
      final request = await client.postUrl(
        endpoint(host, servicePort, 'hello'),
      );
      request.followRedirects = false;
      request.headers.contentType = ContentType.json;
      request.add(
        utf8.encode(
          jsonEncode({...hello, 'reply': announcement['ask'], 'target': key}),
        ),
      );
      final response = await request.close().timeout(_openingTimeout);
      if (response.statusCode != HttpStatus.ok) return;
      final data = await body(response, limit: 2048).timeout(_openingTimeout);
      if (generation == _generation &&
          data['id'] == key &&
          data['port'] == servicePort &&
          active) {
        notice(data, host);
      }
    } on Object {
      // IPv4 discovery and existing trusted routes continue independently.
    } finally {
      client.close(force: true);
      _probes.remove(client);
      if (generation == _generation) _linkProbes.remove(host);
    }
  }
}
