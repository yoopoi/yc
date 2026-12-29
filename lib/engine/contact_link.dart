part of 'mesh.dart';

// The device ID is the SHA-256 fingerprint of its pinned TLS certificate.
// The proof authorizes exactly this action, direction and pairing generation.
// It is never accepted as a bearer token for any other request.
String _removalProof(String token, String from, String to, bool eraseChat) =>
    Hmac(sha256, utf8.encode(token))
        .convert(
          utf8.encode(
            jsonEncode(['SyncDesk contact removal v1', from, to, eraseChat]),
          ),
        )
        .toString();

bool _sameProof(dynamic proof, dynamic expected) {
  if (!validId(proof) || !validId(expected)) return false;
  var difference = 0;
  for (var i = 0; i < 64; i++) {
    difference |=
        (proof as String).codeUnitAt(i) ^ (expected as String).codeUnitAt(i);
  }
  return difference == 0;
}

extension _ContactLink on Mesh {
  Json get _removals => settings['contactRemovals'] ??= <String, dynamic>{};
  Json get _contactCleanup =>
      settings['contactCleanup'] ??= <String, dynamic>{};

  Future<void> _removeContact(String key, {required bool eraseChat}) async {
    final token = trusted[key]?['token'];
    if (!validId(key) || key == id || !validId(token)) {
      throw const FormatException('设备尚未配对');
    }
    final route = peers[key];
    _removals[key] = {
      'proof': _removalProof(token, id, key, eraseChat),
      'eraseChat': eraseChat,
    };
    await _revokeContact(key, eraseChat);
    final delivery = _deliverRemoval(key, route);
    // A stale address must never keep the local UI waiting for a timeout.
    if (route?['online'] == true) {
      await delivery.timeout(
        const Duration(milliseconds: 900),
        onTimeout: () {},
      );
    } else {
      unawaited(delivery);
    }
  }

  Future<void> _revokeContact(String key, bool eraseChat) {
    // No await between checking the current token and removing authority.
    _contactCleanup[key] = eraseChat;
    _forgetPeer(key);
    return _finishContactCleanup(key, eraseChat);
  }

  Future<void> _finishContactCleanup(String key, bool eraseChat) async {
    if (!_removingContacts.add(key)) return;
    try {
      // Crash recovery runs before network access resumes. Until cleanup is
      // complete a new pairing cannot inherit old work or be erased by it.
      await persist();
      await onContactRemoved(key, eraseChat: eraseChat);
      _contactCleanup.remove(key);
      await persist();
    } finally {
      _removingContacts.remove(key);
    }
  }

  Future<void> _resumeContactCleanup() async {
    for (final key in _contactCleanup.keys.toList()) {
      final erase = _contactCleanup[key];
      if (!validId(key) ||
          key == id ||
          erase is! bool ||
          trusted.containsKey(key)) {
        continue;
      }
      try {
        await _finishContactCleanup(key, erase);
      } catch (_) {
        warning = '旧配对清理未完成，请检查本地存储后重试';
      }
    }
  }

  bool _authorizedRemoval(String key, Json data) {
    final token = trusted[key]?['token'], erase = data['eraseChat'];
    return validId(token) &&
        erase is bool &&
        _sameProof(data['proof'], _removalProof(token, key, id, erase));
  }

  // If only the former peer can initiate a connection, respond to its
  // pinned status request. Check the old bearer against the one-use proof,
  // without keeping the bearer or granting access to status or other data.
  Json? _removalReply(String key, String? authorization) {
    final removal = _removals[key];
    if (removal == null || authorization?.startsWith('Bearer ') != true) {
      return null;
    }
    final token = authorization!.substring(7);
    if (!validId(token)) return null;
    final proof = _removalProof(token, id, key, removal['eraseChat']);
    return _sameProof(removal['proof'], proof) ? removal : null;
  }

  Future<void> _acceptRemovalReply(String key, Json route, Json data) async {
    if (!_authorizedRemoval(key, data)) return;
    await _revokeContact(key, data['eraseChat']);
    // Do not echo extra fields from the remote or send secrets to a route
    // supplied by its response. The client pins the same original peer.
    unawaited(_postRemoval(key, route, {'proof': data['proof']}, ack: true));
  }

  Future<void> _receiveRemoval(
    HttpRequest q,
    String key, {
    required bool ack,
  }) async {
    if (q.method != 'POST' || q.uri.hasQuery) {
      throw const FormatException('解除配对请求无效');
    }
    final generation = _generation;
    final data = await body(q, limit: 1024);
    if (!active || generation != _generation) {
      throw const FormatException('连接已变更');
    }
    final response = q.response;
    final proof = data['proof'];
    if (ack) {
      if (_sameProof(proof, _removals[key]?['proof'])) {
        await _ackRemoval(key, proof);
        reply(response, {'status': 'removed'});
        return;
      }
    } else if (_authorizedRemoval(key, data)) {
      // The authenticated header alone selects the conversation. Ignore
      // any peer, device, path or other user data supplied in the body.
      await _revokeContact(key, data['eraseChat']);
      reply(response, {'status': 'removed'});
      return;
    } else if (_contactCleanup.containsKey(key)) {
      response.statusCode = 503;
      reply(response, {'error': '正在清理旧配对'});
      return;
    }
    // Do not distinguish absent, superseded and already applied pairings.
    // A pinned stale response also settles a retry after a lost receipt.
    response.statusCode = 403;
    reply(response, {'status': 'obsolete', 'error': '旧配对无效'});
  }

  Future<void> _ackRemoval(String key, String proof) async {
    if (!_sameProof(proof, _removals[key]?['proof'])) return;
    _removals.remove(key);
    await persist();
  }

  void _retryContactRemovals() {
    for (final key in _removals.keys.toList()) {
      unawaited(_deliverRemoval(key, peers[key]));
    }
  }

  Future<void> _deliverRemoval(String key, Json? route) async {
    final removal = _removals[key];
    if (route == null ||
        removal == null ||
        trusted.containsKey(key) ||
        _sendingRemovals.length >= 4 ||
        !_sendingRemovals.add(key)) {
      return;
    }
    try {
      if (await _postRemoval(key, route, removal)) {
        await _ackRemoval(key, removal['proof']);
      }
    } catch (_) {
      warning = '解除配对回执保存失败，请检查本地存储';
    } finally {
      _sendingRemovals.remove(key);
      // A newer discovery may have arrived while the old socket timed out.
      final next = peers[key];
      if (next != null &&
          (next['host'] != route['host'] ||
              next['port'] != route['port'] ||
              next['via'] != route['via'])) {
        unawaited(_deliverRemoval(key, next));
      }
    }
  }

  Future<bool> _postRemoval(
    String key,
    Json route,
    Json data, {
    bool ack = false,
  }) async {
    final host = route['host'], port = route['port'], via = route['via'];
    if (!active ||
        server == null ||
        route['id'] != key ||
        port is! int ||
        (!testing && port != servicePort) ||
        (via == null ? !_allowedAddress(host) : !_canRelay(via, key))) {
      return false;
    }
    // This client has no general-purpose bearer capability. Discovery only
    // supplies a route, never an identity or a certificate to trust.
    final client = _newClient(key, via: via, target: host);
    final generation = _generation;
    _probes.add(client);
    try {
      final op = ack ? 'contact-remove-ack' : 'contact-remove';
      final request = await client
          .postUrl(endpoint(host, port, op))
          .timeout(_openingTimeout);
      request.followRedirects = false;
      request.headers
        ..set('x-peer', id)
        ..contentType = ContentType.json;
      request.add(utf8.encode(jsonEncode(data)));
      final response = await request.close().timeout(_openingTimeout);
      final result = await body(response, limit: 1024).timeout(_openingTimeout);
      return generation == _generation &&
          (response.statusCode == 200 && result['status'] == 'removed' ||
              response.statusCode == 403 && result['status'] == 'obsolete');
    } catch (_) {
      // Try again after discovery, network changes or an inbound heartbeat.
      return false;
    } finally {
      client.close(force: true);
      _probes.remove(client);
    }
  }
}
