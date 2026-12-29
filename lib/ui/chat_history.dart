part of '../main.dart';

bool _composing(TextEditingController controller) {
  final value = controller.value;
  return value.isComposingRangeValid && !value.composing.isCollapsed;
}

extension _HistoryNavigation on _Workspace {
  Future<void> _globalSearch() async {
    if (_composing(search)) return;
    final initial = search.text.trim();
    FocusManager.instance.primaryFocus?.unfocus();
    final hit = await Navigator.push<J>(
      context,
      CupertinoPageRoute<J>(
        builder: (ctx) => _ChatLibrary(
          host: this,
          initialQuery: initial,
          close: () => Navigator.pop(ctx),
          locate: (row) => Navigator.pop(ctx, row),
        ),
      ),
    );
    if (mounted && hit != null) _locateChat(hit);
  }

  void _locateChat(J row) {
    final String peer = row['peer'];
    if (peer != me['id'] && device(peer)?['paired'] != true) {
      info('此会话已不可用');
      return;
    }
    _nextLocation = (peer, row['id'] as String);
    _locationChange++;
    go('chat', id: peer);
  }

  void _returnToLatest(String peer) {
    if (!mounted || here.device != peer) return;
    updateUI(() {
      _nextLocation = null;
      _locationChange++;
    });
  }
}

extension _ConversationLibrary on _ConversationState {
  void _toggleLibrary(bool show) {
    if (!mounted) return;
    _showEmoji(false);
    _focus.unfocus();
    _changeSelection(() {
      _library = show;
      host._libraryActive = show;
    });
    if (!show) {
      // A star or a deletion can affect a message on an older page.
      if (_anchor != null) {
        host._locateChat({'peer': peer, 'id': _anchor});
      } else {
        _refreshIds.addAll(_messages.map((row) => row['id'] as String));
        unawaited(_fetch());
      }
    }
  }

  Widget _libraryPanel() => PopScope(
    canPop: false,
    child: _ChatLibrary(
      host: host,
      peer: peer,
      close: () => _toggleLibrary(false),
      locate: host._locateChat,
      open: _openChatFile,
      forward: _forwardRows,
      remove: _deleteRows,
      menu: _messageMenu,
      wrapDrag: _draggableMessage,
    ),
  );

  Future<void> _favorite(J m) async {
    final value = m['favorite'] != true;
    final result = await host.run('chatFavorite', {
      'device': peer,
      'id': m['id'],
      'value': value,
    });
    if (!mounted || result == null) return;
    _changeSelection(() {
      for (final item in _messages.where((v) => v['id'] == m['id'])) {
        item['favorite'] = result['favorite'] ?? value;
      }
    });
    host.info(value ? '已加入收藏' : '已取消收藏');
  }

  Future<void> _openChatFile(J row) async {
    if (!_canDragOut(row)) {
      host.info('文件尚未接收完成');
      return;
    }
    await host.previewAttachment(peer, row['id']);
  }

  Widget _locationBar() => ColoredBox(
    color: pale,
    child: Row(
      children: [
        const SizedBox(width: 12),
        Icon(I.locateFixed, size: 16, color: blue),
        tiny,
        Expanded(child: txt('历史消息', size: 12, c: blue, bold: true)),
        if (_newer)
          Hit(
            Padding(
              padding: const EdgeInsets.all(10),
              child: txt('查看后续', size: 12, c: blue),
            ),
            _following,
          ),
        Hit(
          Padding(
            padding: const EdgeInsets.all(10),
            child: txt('回到最新', size: 12, c: blue, bold: true),
          ),
          () => host._returnToLatest(peer),
        ),
      ],
    ),
  );

  Future<void> _following() async {
    if (_loading || !_newer) return;
    final previous = _messages.length;
    await _fetch(after: true);
    if (!mounted || _messages.length == previous) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final pos = _scroll.position;
      final offset =
          (pos.pixels > 0 ? 0.0 : pos.pixels) - pos.viewportDimension * .68;
      _scroll.jumpTo(offset.clamp(pos.minScrollExtent, 0.0));
    });
  }

  // The target sits at scroll offset zero. Earlier and later messages are
  // laid out on opposite sides so neither insertions nor live polling can
  // move a reader away from the original match.
  Widget _locatedHistory(Widget Function(int) tile, EdgeInsets padding) {
    const center = ValueKey('history-pivot');
    final pivot = _messages.indexWhere((row) => row['id'] == _anchor);
    final following = _messages.length - pivot - 1;
    return CustomScrollView(
      controller: _scroll,
      reverse: true,
      center: center,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      slivers: [
        if (following > 0 || _newer)
          SliverPadding(
            padding: EdgeInsets.symmetric(horizontal: padding.left),
            sliver: SliverList.builder(
              itemCount: following + (_newer ? 1 : 0),
              itemBuilder: (_, i) => i == following
                  ? Center(
                      child: button(
                        I.chevronDown,
                        '加载后续消息',
                        _following,
                        compact: true,
                      ),
                    )
                  : tile(pivot + i + 1),
            ),
          ),
        SliverPadding(
          key: center,
          padding: padding,
          sliver: SliverList.builder(
            itemCount: pivot + 1 + (_older ? 1 : 0),
            itemBuilder: (_, i) {
              final child = tile(pivot - i);
              if (i != 0) return child;
              return Container(
                key: ValueKey('located-$_anchor'),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                decoration: BoxDecoration(
                  border: Border.all(color: paperMode ? ink : blue, width: 1.6),
                  color: paperMode ? white : blue.withValues(alpha: .06),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: child,
              );
            },
          ),
        ),
      ],
    );
  }
}
