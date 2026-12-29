part of '../main.dart';

enum _PairDecision {
  accept,
  acceptTerminal,
  reject,
  paired,
  manual,
  crossed,
  withdrawn,
}

extension _Pairing on _Workspace {
  List<J> get _incomingPairs => List<J>.from(state['pairRequests'] ?? const []);

  J? _pendingPair([String? id]) {
    final now = DateTime.now().millisecondsSinceEpoch;
    return _incomingPairs
        .where(
          (p) =>
              (id == null || p['id'] == id) &&
              p['until'] > now &&
              device(p['id'])?['paired'] != true,
        )
        .firstOrNull;
  }

  // The main workspace owns the one open request, even in split view. Wait
  // for other dialogs, editing and drag gestures to finish before prompting.
  void _syncPairDialog() {
    if (_pairing) {
      _refreshPairDialog?.call();
      return;
    }
    if ((state['pairRequests'] as List?)?.isNotEmpty != true) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _pairing ||
          _drag.payload != null ||
          _drag.hover.value != null ||
          FocusManager.instance.primaryFocus?.context
                  ?.findAncestorWidgetOfExactType<EditableText>() !=
              null) {
        return;
      }
      final incoming = _pendingPair();
      if (incoming == null) return;
      if (ModalRoute.of(context)?.isCurrent == true) {
        unawaited(pair(incoming));
      } else {
        _handoffDeviceList?.call();
      }
    });
  }

  Future<void> pair(J peer) async {
    if (_isRight) return _host.pair(peer);
    if (_pairing || !mounted) return;
    _pairing = true;
    schedulePoll();
    final id = peer['id'] as String;
    try {
      final incoming = _pendingPair(id);
      if (incoming != null) {
        await _answerPair(incoming);
        return;
      }
      J sent;
      try {
        sent = await widget.call('pairRequest', {'device': id});
      } catch (error) {
        if (mounted) await _pairByCode(peer, error: errorText(error));
        return;
      }
      if (sent['request'] == null) {
        if (mounted) await _pairByCode(peer);
        return;
      }
      final key = {'device': id, 'request': sent['request']};
      _PairDecision? result;
      try {
        if (!mounted) return;
        result = await _pairDialog({...peer, ...sent}, incoming: false);
      } finally {
        // Also cancel on back, tapping the scrim, falling back to a PIN or
        // when the peer has already completed this particular request.
        await run('pairCancel', key);
      }
      if (!mounted) return;
      if (result == _PairDecision.paired || device(id)?['paired'] == true) {
        info('设备已配对');
        if (device(id)?['paired'] == true) go('detail', id: id);
      } else if (result == _PairDecision.manual) {
        await _pairByCode(peer);
      } else if (result == _PairDecision.crossed) {
        final other = _pendingPair(id);
        if (other != null) await _answerPair(other);
      }
    } finally {
      _pairing = false;
      if (mounted) schedulePoll();
    }
  }

  Future<void> _answerPair(J peer) async {
    final answer = await _pairDialog(peer, incoming: true);
    if (!mounted ||
        answer == _PairDecision.withdrawn ||
        answer == _PairDecision.paired ||
        device(peer['id'])?['paired'] == true) {
      return;
    }
    final accept =
        answer == _PairDecision.accept ||
        answer == _PairDecision.acceptTerminal;
    await run('pairAnswer', {
      'device': peer['id'],
      'request': peer['request'],
      'accept': accept,
      if (accept && _canGrantTerminal(peer))
        'terminal': answer == _PairDecision.acceptTerminal,
    }, accept ? '已同意连接' : null);
    if (accept &&
        mounted &&
        chatOnly &&
        device(peer['id'])?['paired'] == true) {
      go('chat', id: peer['id']);
    }
  }

  Future<_PairDecision?> _pairDialog(J peer, {required bool incoming}) async {
    final id = peer['id'] as String;
    final request = peer['request'] as String;
    final until = peer['until'] as int;
    final expiry = DateTime.fromMillisecondsSinceEpoch(until);
    var expired = !expiry.isAfter(DateTime.now());
    final timer = Timer(expiry.difference(DateTime.now()), () {
      expired = true;
      _refreshPairDialog?.call();
    });
    _PairDecision? autoClose;
    String? failure;
    var terminal = false, saving = false;
    String? grantError;

    void check() {
      autoClose = null;
      if (device(id)?['paired'] == true) {
        autoClose = _PairDecision.paired;
        return;
      }
      expired = expired || !expiry.isAfter(DateTime.now());
      if (incoming) {
        if (expired ||
            !_incomingPairs.any(
              (p) => p['id'] == id && p['request'] == request,
            )) {
          autoClose = _PairDecision.withdrawn;
        }
        return;
      }
      final outgoing = state['pairOutgoing'] as J?;
      final current = outgoing?['id'] == id && outgoing?['request'] == request
          ? outgoing
          : null;
      if (current?['status'] == 'paired') {
        autoClose = _PairDecision.paired;
        return;
      }
      failure = switch (current?['status']) {
        'declined' => '对方已拒绝连接',
        'expired' => '连接请求已过期',
        'error' => current?['error'] ?? '无法发送连接请求',
        _ => expired ? '连接请求已过期' : null,
      };
      // Both parties keep the same request when they tap at the same time.
      final other = _pendingPair(id);
      if (other != null &&
          (failure != null ||
              (other['request'] as String).compareTo(request) < 0)) {
        autoClose = _PairDecision.crossed;
      }
    }

    try {
      check();
      if (autoClose != null) return autoClose;
      return await popup<_PairDecision>(
        incoming ? '连接请求' : '与 ${peer['name']} 配对',
        (ctx, update) {
          Future<void> grant(bool enabled) async {
            if (saving) return;
            update(() {
              terminal = enabled;
              grantError = null;
              saving = !incoming;
            });
            if (incoming) return;
            try {
              await widget.call('terminalGrant', {
                'device': id,
                'request': request,
                'enabled': enabled,
              });
            } catch (error) {
              terminal = !enabled;
              grantError = errorText(error);
            } finally {
              if (ctx.mounted) update(() => saving = false);
            }
          }

          void finish(_PairDecision? decision) {
            if (!ctx.mounted || ModalRoute.of(ctx)?.isCurrent != true) return;
            check();
            Navigator.pop(ctx, autoClose ?? decision);
          }

          _refreshPairDialog = () {
            if (!ctx.mounted || ModalRoute.of(ctx)?.isCurrent != true) return;
            final last = failure;
            check();
            if (autoClose != null) {
              finish(autoClose);
            } else if (last != failure) {
              update(() {});
            }
          };
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    isMobilePlatform(peer['platform'])
                        ? I.smartphone
                        : I.monitor,
                    color: paperMode ? ink : blue,
                    size: 26,
                  ),
                  gap,
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        txt(peer['name'], size: 16, bold: true, lines: 2),
                        txt(
                          '${peer['platform']} · ${shortId(id)}',
                          c: sub,
                          size: 12,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              gap,
              if (failure != null)
                Text(failure!, style: style(14, red))
              else ...[
                Text(
                  incoming ? '这台设备希望与你连接' : '等待对方同意',
                  style: style(15, ink, FontWeight.w600),
                ),
                gap,
                Container(
                  decoration: box(color: paperMode ? sheetTone : pale, r: 10),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Column(
                    children: [
                      txt('核对码', c: sub, size: 13),
                      FittedBox(
                        child: Text(
                          peer['code'],
                          style: style(
                            32,
                            blue,
                            FontWeight.w600,
                          ).copyWith(letterSpacing: 5),
                        ),
                      ),
                    ],
                  ),
                ),
                gap,
                Text(
                  '请确认两端核对码一致。连接后双方可以读取彼此的整个共享目录，在线时可互相获取系统剪贴板。可在会话选项中调整权限。',
                  style: style(13, sub),
                ),
                if (_canGrantTerminal(peer)) ...[
                  gap,
                  DecoratedBox(
                    decoration: box(color: canvasTone, r: 10),
                    child: _terminalPermission(terminal, saving ? null : grant),
                  ),
                  if (grantError != null)
                    Text(grantError!, style: style(13, red)),
                ],
              ],
              if (!incoming) ...[
                gap,
                button(
                  I.keyRound,
                  '改用 8 位配对码',
                  () => finish(_PairDecision.manual),
                ),
              ],
            ],
          );
        },
        footer: (ctx, _) => incoming
            ? Row(
                children: [
                  Expanded(
                    child: button(
                      I.x,
                      '拒绝',
                      () => Navigator.pop(ctx, _PairDecision.reject),
                    ),
                  ),
                  gap,
                  Expanded(
                    child: _primary(I.check, '直接连接', () {
                      check();
                      final choice = terminal
                          ? _PairDecision.acceptTerminal
                          : _PairDecision.accept;
                      Navigator.pop(ctx, autoClose ?? choice);
                    }),
                  ),
                ],
              )
            : button(I.x, '取消', () => Navigator.pop(ctx)),
      );
    } finally {
      timer.cancel();
      _refreshPairDialog = null;
    }
  }
}
