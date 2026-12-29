part of 'mesh.dart';

// Only the public fields in view leave the engine. A user can compare the
// short number on both screens, but it cannot redeem an invitation.
class _PairInvite {
  _PairInvite(
    this.id,
    this.request,
    this.secret,
    this.code,
    this.device,
    this.host,
  );
  final String id, request, secret, code, host;
  final Json device;
  final int until = now + 120000;
  int lastContact = now;
  String status = 'pending';
  String? challenge, error, issuedToken;
  bool committing = false;
  bool terminal = false;

  Json get view => {
    'id': id,
    'request': request,
    'code': code,
    'until': until,
    'status': status,
    'name': device['name'],
    'platform': device['platform'],
    'error': ?error,
  };

  // Bind the sender certificate, target, displayed identity and code to a
  // fresh challenge. Works even when the recipient cannot dial back (NAT).
  Uint8List proof(String target, Json source) => utf8.encode(
    jsonEncode([
      'SyncDesk pairing v1',
      target,
      source['id'],
      source['port'],
      source['name'],
      source['platform'],
      request,
      secret,
      code,
      challenge,
    ]),
  );
}

const _pairAlgorithm = 'SHA-256/ECDSA';

bool _verifyInvite(_PairInvite invite, String target, Json args) {
  try {
    final pem = args['certificate'] as String;
    if (fingerprint(CryptoUtils.getBytesFromPEMString(pem)) != invite.id) {
      return false;
    }
    final cert = X509Utils.x509CertificateFromPem(pem);
    final hex = cert.tbsCertificate!.subjectPublicKeyInfo.bytes!;
    final bytes = Uint8List.fromList([
      for (final pair in StringUtils.chunk(hex, 2)) int.parse(pair, radix: 16),
    ]);
    return CryptoUtils.ecVerifyBase64(
      CryptoUtils.ecPublicKeyFromDerBytes(bytes),
      invite.proof(target, invite.device),
      args['signature'] as String,
      algorithm: _pairAlgorithm,
    );
  } catch (_) {
    return false;
  }
}

extension DirectPairing on Mesh {
  // Only a local Windows UI action may set this flag. It is never taken
  // from the other party's request, discovery announcement or status.
  bool setPairTerminal(String peer, String request, bool enabled) {
    final invitation = _outgoingPair;
    if (platform != 'Windows' ||
        invitation == null ||
        invitation.device['platform'] != 'Android' ||
        invitation.id != peer ||
        invitation.request != request ||
        invitation.status != 'pending' ||
        invitation.until <= now) {
      throw const FormatException('配对请求已失效，请在设备详情中设置终端权限');
    }
    invitation.terminal = enabled;
    return true;
  }

  void _clearPairing() {
    _incomingPairs.clear();
    _inviteRate.clear();
    final outgoing = _outgoingPair;
    if (outgoing?.status == 'pending') {
      outgoing!.status = 'error';
      outgoing.error = '连接已中断，请重新发送配对请求';
    }
  }

  void _expirePairing() {
    final time = now;
    _incomingPairs.removeWhere(
      (key, invitation) =>
          !invitation.committing &&
          (time >= invitation.until ||
              (invitation.status != 'paired' &&
                  (time - invitation.lastContact > 12000 ||
                      trusted.containsKey(key)))),
    );
    _inviteRate.removeWhere((_, times) => time - times.last >= 30000);
    final outgoing = _outgoingPair;
    if (outgoing != null &&
        !outgoing.committing &&
        outgoing.status == 'pending' &&
        time >= outgoing.until) {
      outgoing.status = 'expired';
    }
  }

  Json pairingState() {
    _expirePairing();
    return {
      'pairRequests': [
        for (final request in _incomingPairs.values)
          if (request.status == 'pending') request.view,
      ],
      'pairOutgoing': _outgoingPair?.view,
    };
  }

  Future<Json> pairingAction(String op, String peer, Json args) async {
    _expirePairing();
    if (op == 'pairCancel') {
      final outgoing = _outgoingPair;
      if (outgoing == null ||
          outgoing.id != peer ||
          outgoing.request != args['request'] ||
          outgoing.committing) {
        return {};
      }
      _outgoingPair = null;
      if (outgoing.status == 'pending') {
        try {
          await _pairMessage(
            outgoing,
            'cancel',
          ).timeout(const Duration(seconds: 2));
        } catch (_) {
          // The other side drops an unrefreshed request automatically.
        }
      }
      return {};
    }
    if (!active ||
        server == null ||
        !validId(peer) ||
        peer == id ||
        trusted.containsKey(peer)) {
      throw const FormatException('设备已经配对或当前不可用');
    }
    if (op == 'pairAnswer') {
      final invitation = _incomingPairs[peer];
      if (invitation == null ||
          invitation.request != args['request'] ||
          invitation.status != 'pending' ||
          args['accept'] is! bool) {
        throw const FormatException('配对请求已失效');
      }
      invitation.terminal =
          platform == 'Windows' &&
          invitation.device['platform'] == 'Android' &&
          args['terminal'] == true;
      invitation.status = args['accept'] ? 'approved' : 'declined';
      return {};
    }
    final device = peers[peer];
    if (op != 'pairRequest' ||
        device == null ||
        device['via'] != null ||
        !_allowedAddress(device['host'])) {
      throw const FormatException('请先在当前网络重新发现对方设备');
    }
    if (_outgoingPair?.status == 'pending') {
      if (_outgoingPair?.id == peer) return _outgoingPair!.view;
      throw const FormatException('请先结束当前配对请求');
    }
    final outgoing = _PairInvite(
      peer,
      randomKey(),
      randomKey(),
      Random.secure().nextInt(1000000).toString().padLeft(6, '0'),
      Json.from(device),
      device['host'],
    );
    _outgoingPair = outgoing;
    unawaited(_sendInvite(outgoing));
    return outgoing.view;
  }

  Future<Json> _pairMessage(
    _PairInvite invitation,
    String action, [
    Json? extra,
  ]) async {
    final result = await request(
      invitation.id,
      'pair-request',
      data: {
        'request': invitation.request,
        'secret': invitation.secret,
        'action': action,
        ...?extra,
      },
    ).timeout(const Duration(seconds: 7));
    return body(result, limit: 2048);
  }

  Future<void> _sendInvite(_PairInvite invitation) async {
    final target = invitation.id;
    bool current() =>
        active &&
        identical(_outgoingPair, invitation) &&
        invitation.status == 'pending' &&
        !trusted.containsKey(target);
    final source = hello;
    try {
      final start = await _pairMessage(invitation, 'begin', {
        ...source,
        'code': invitation.code,
      });
      if (!current()) return;
      if (!validId(start['challenge'])) throw const FormatException('请更新对方客户端');
      invitation.challenge = start['challenge'];
      final signature = CryptoUtils.ecSign(
        CryptoUtils.ecPrivateKeyFromPem(settings['key']),
        invitation.proof(target, source),
        algorithmName: _pairAlgorithm,
      );
      var answer = await _pairMessage(invitation, 'prove', {
        'certificate': settings['cert'],
        'signature': CryptoUtils.ecSignatureToBase64(signature),
      });
      while (current()) {
        if (now >= invitation.until || answer['status'] == 'expired') {
          invitation.status = 'expired';
          return;
        }
        if (answer['status'] == 'declined') {
          invitation.status = 'declined';
          return;
        }
        if (answer['status'] == 'approved') {
          invitation.committing = true;
          Json result;
          try {
            result = await _pairMessage(invitation, 'commit');
          } catch (error) {
            if (error is! IOException && error is! TimeoutException) rethrow;
            if (!current()) return;
            result = await _pairMessage(invitation, 'commit');
          }
          if (!current()) return;
          if (!validId(result['token'])) throw const FormatException('配对确认失败');
          notice(invitation.device, invitation.host);
          await _trust(target, result['token'], terminal: invitation.terminal);
          invitation.status = 'paired';
          unawaited(check(target));
          return;
        }
        if (answer['status'] != 'pending') {
          throw const FormatException('配对状态已变更');
        }
        await Future<void>.delayed(const Duration(milliseconds: 650));
        if (!current()) return;
        answer = await _pairMessage(invitation, 'poll');
      }
    } catch (e) {
      if (!current()) return;
      invitation.status = 'error';
      invitation.error = e is FormatException && e.message != '请重新配对'
          ? e.message
          : '能发现设备，但连接未建立。请确认对方应用在前台，尝试切换 Wi-Fi 或使用双方都已配对的设备中继。';
    } finally {
      invitation.committing = false;
    }
  }

  Future<Json> _receiveInvite(String peer, String host, Json args) async {
    _expirePairing();
    final action = args['action'],
        request = args['request'],
        secret = args['secret'];
    if (!validId(request) || !validId(secret)) {
      throw const FormatException('无效配对请求');
    }
    final invitation = _incomingPairs[peer];
    if (action == 'begin') {
      if (trusted.containsKey(peer)) throw const FormatException('设备已经配对');
      final code = args['code'], peerPort = args['port'];
      if (args['id'] != peer ||
          code is! String ||
          !RegExp(r'^[0-9]{6}$').hasMatch(code) ||
          !const ['Windows', 'Android'].contains(args['platform']) ||
          args['name'] is! String ||
          cleanName(args['name']) != args['name'] ||
          peerPort is! int ||
          peerPort < 1 ||
          peerPort > 65535 ||
          !testing && peerPort != servicePort) {
        throw const FormatException('设备信息无效');
      }
      if (invitation != null && invitation.status != 'declined' ||
          _incomingPairs.length >= 12 ||
          peers.length >= 128 && !peers.containsKey(peer)) {
        throw const FormatException('已有配对请求，请稍后再试');
      }
      final times = _inviteRate[host] ?? [];
      times.removeWhere((t) => now - t >= 30000);
      if (times.length >= 6 ||
          !_inviteRate.containsKey(host) && _inviteRate.length >= 64) {
        throw const FormatException('配对请求频繁，请稍后重试');
      }
      _inviteRate[host] = times..add(now);
      final next =
          _PairInvite(peer, request, secret, code, {
              'id': peer,
              'name': args['name'],
              'platform': args['platform'],
              'port': peerPort,
            }, host)
            ..challenge = randomKey()
            ..status = 'verifying';
      _incomingPairs[peer] = next;
      return {'challenge': next.challenge};
    }
    if (invitation == null ||
        invitation.request != request ||
        invitation.host != host ||
        invitation.secret != secret) {
      return {'status': 'expired'};
    }
    if (action == 'cancel' &&
        !invitation.committing &&
        invitation.status != 'paired') {
      _incomingPairs.remove(peer);
      return {};
    }
    if (action == 'prove' && invitation.status == 'verifying') {
      if (!_verifyInvite(invitation, id, args)) {
        _incomingPairs.remove(peer);
        throw const FormatException('无法验证对方的设备身份');
      }
      invitation.status = 'pending';
      notice(invitation.device, host);
      return {'status': 'pending'};
    }
    if (action == 'poll' && invitation.status != 'verifying') {
      invitation.lastContact = now;
      return {'status': invitation.status};
    }
    if (action == 'commit') {
      if (invitation.status == 'paired' &&
          invitation.issuedToken != null &&
          trusted[peer]?['token'] == invitation.issuedToken) {
        return {'token': invitation.issuedToken};
      }
      if (invitation.status == 'approved' &&
          !invitation.committing &&
          !trusted.containsKey(peer)) {
        invitation.committing = true;
        try {
          notice(invitation.device, host);
          if (!peers.containsKey(peer)) throw const FormatException('设备已离线');
          final token = randomKey();
          await _trust(peer, token, terminal: invitation.terminal);
          invitation.issuedToken = token;
          invitation.status = 'paired';
          pin = null;
          unawaited(check(peer));
          return {'token': token};
        } finally {
          invitation.committing = false;
        }
      }
    }
    throw const FormatException('配对请求已失效');
  }
}
