part of '../main.dart';

extension _Chat on _Workspace {
  List<J> get _chatSummaries => List<J>.from(state['chats'] ?? const []);
  int get _unreadCount {
    final paired = pairedDevices.map((d) => d['id']).toSet();
    return _chatSummaries.fold(
      0,
      (count, m) => paired.contains(m['peer'])
          ? count + (m['unread'] as int? ?? 0)
          : count,
    );
  }

  String _snippet(J? message, String id) {
    if (device(id)?['pendingName'] case final String label) {
      return '等待同步新名称 · $label';
    }
    final draft = _chatDrafts[id];
    if (id != here.device && draft != null && draft.trim().isNotEmpty) {
      return '[草稿] $draft';
    }
    if (message == null) return id == me['id'] ? '保存文字和文件' : '发送消息或文件';
    final mine = message['mine'] == true;
    final prefix = switch (message['state']) {
      'sending' => device(id)?['online'] == true ? '[发送中] ' : '[等待上线] ',
      'error' => mine ? '[发送失败] ' : '[接收失败] ',
      'reconnecting' => _awaitingPeer(message) ? '[等待上线] ' : '[重连中] ',
      'waiting' when !mine => '[待接收] ',
      _ => mine && id != me['id'] ? '我 · ' : '',
    };
    final text = message['kind'] == 'file'
        ? '[文件] ${message['name']}'
        : (message['text'] as String? ?? '').replaceAll(
            RegExp(r'[\r\n]+'),
            ' ',
          );
    return '$prefix$text';
  }

  String _fingerprint(J d) {
    if (!devices.any((p) => p['id'] != d['id'] && p['name'] == d['name'])) {
      return '';
    }
    final String id = d['id'];
    return (id.length > 6 ? id.substring(0, 6) : id).toUpperCase();
  }

  String _chatName(String id) {
    if (id == me['id']) return '我的本地';
    final d = device(id);
    if (d == null) return '未知设备';
    final suffix = _fingerprint(d);
    return suffix.isEmpty ? d['name'] : '${d['name']}  $suffix';
  }

  Widget _chatTitle(J d, {bool large = false}) {
    if (d['id'] == me['id']) {
      return txt('我的本地', size: large ? 16 : 15, bold: true);
    }
    final suffix = _fingerprint(d);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(child: txt(d['name'], size: large ? 16 : 14, bold: true)),
        if (suffix.isNotEmpty) ...[
          tiny,
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            decoration: box(color: sheetTone, r: 5),
            child: txt(suffix, c: sub, size: 11),
          ),
        ],
      ],
    );
  }

  Widget _peerRow(J d, J? last) {
    final String id = d['id'];
    final current = id == here.device;
    final int unread = last?['unread'] ?? 0;
    final stamp = _chatTime(last?['at']);
    return _contactDropTarget(
      this,
      d,
      Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: DecoratedBox(
          decoration: box(
            color: current ? pale : sheetTone,
            border: paperMode && current,
            r: 10,
          ),
          child: Hit(
            Padding(
              padding: const EdgeInsets.fromLTRB(0, 13, 10, 13),
              child: Row(
                children: [
                  Container(
                    width: 3,
                    height: 30,
                    decoration: box(
                      color: current
                          ? (paperMode ? ink : blue)
                          : const Color(0x00000000),
                      border: false,
                    ),
                  ),
                  const SizedBox(width: 9),
                  _avatar(d, selected: current),
                  gap,
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(child: _chatTitle(d)),
                            if (id == me['id'] && stamp.isEmpty)
                              Icon(I.pin, size: 14, color: sub),
                            if (stamp.isNotEmpty) ...[
                              tiny,
                              txt(stamp, size: 11, c: unread > 0 ? blue : sub),
                            ],
                          ],
                        ),
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            Expanded(
                              child: txt(
                                _snippet(last, id),
                                size: 13,
                                c: unread > 0 ? ink : sub,
                              ),
                            ),
                            if (unread > 0) ...[tiny, ?badge(unread)],
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            () {
              if (!current) go('chat', id: id, record: local);
            },
            secondary: id == me['id'] ? null : () => _contactMenu(id),
          ),
        ),
      ),
    );
  }

  Widget chat() {
    final summaries = {for (final m in _chatSummaries) m['peer']: m};
    final peers = pairedDevices;
    int latest(J d) => summaries[d['id']]?['at'] ?? 0;
    peers.sort((a, b) {
      final delta = latest(b).compareTo(latest(a));
      if (delta != 0) return delta;
      if (a['online'] != b['online']) return a['online'] == true ? -1 : 1;
      return (a['name'] as String).compareTo(b['name']);
    });
    final visible = [me, ...peers]
        .where(
          (d) =>
              query.isEmpty ||
              _chatName(d['id']).toLowerCase().contains(query) ||
              _snippet(
                summaries[d['id']],
                d['id'],
              ).toLowerCase().contains(query),
        )
        .toList();
    final list = ColoredBox(
      color: sheetTone,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 12, 8, 8),
            child: Row(
              children: [
                brand(29),
                gap,
                Expanded(child: txt('聊天', size: 21, bold: true)),
                iconBtn(I.settings, '设置', _preferences, small: wide),
                iconBtn(I.circlePlus, '添加设备', addDevice, c: blue, small: wide),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 3, 14, 13),
            child: Row(
              children: [
                Expanded(child: searchBox('搜索会话')),
                const SizedBox(width: 4),
                KeyedSubtree(
                  key: const ValueKey('chat-global-search'),
                  child: iconBtn(
                    I.search,
                    '全局搜索',
                    _globalSearch,
                    small: wide,
                    c: blue,
                  ),
                ),
              ],
            ),
          ),
          if (query.isNotEmpty)
            Hit(
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 4, 14, 12),
                child: Row(
                  children: [
                    Icon(I.history, size: 17, color: blue),
                    gap,
                    Expanded(child: txt('查找全部聊天记录和文件', size: 13, c: blue)),
                    Icon(I.chevronRight, color: sub, size: 15),
                  ],
                ),
              ),
              _globalSearch,
            ),
          Expanded(
            child: visible.isEmpty
                ? Center(
                    child: SingleChildScrollView(
                      child: empty(I.search, '没有匹配的会话', '试试设备名称或最新消息中的关键词。'),
                    ),
                  )
                : ListView(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    children: [
                      for (final d in visible) _peerRow(d, summaries[d['id']]),
                      if (peers.isEmpty && query.isEmpty)
                        Hit(
                          Padding(
                            padding: const EdgeInsets.fromLTRB(12, 12, 8, 12),
                            child: Row(
                              children: [
                                Container(
                                  width: 42,
                                  height: 42,
                                  decoration: box(
                                    color: mist,
                                    r: 13,
                                    border: paperMode,
                                  ),
                                  child: Icon(
                                    I.monitorSmartphone,
                                    color: blue,
                                    size: 21,
                                  ),
                                ),
                                gap,
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      txt(
                                        '连接另一台设备',
                                        size: 14,
                                        bold: true,
                                        c: blue,
                                      ),
                                      const SizedBox(height: 4),
                                      txt('配对后互发消息和文件', size: 13, c: sub),
                                    ],
                                  ),
                                ),
                                Icon(I.chevronRight, color: sub, size: 17),
                              ],
                            ),
                          ),
                          addDevice,
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
    if (here.device.isEmpty) return list;
    final thread = _Conversation(
      key: ValueKey((here.device, _locationChange)),
      host: this,
      call: widget.call,
      peer: here.device,
      latest: summaries[here.device],
      split: wide,
    );
    final panel = _hasChatAction(ChatFileAction.drop)
        ? _chatDropZone(thread)
        : thread;
    if (!wide) return panel;
    return Row(
      children: [
        Container(
          width: (MediaQuery.sizeOf(context).width * .285).clamp(266, 348),
          decoration: BoxDecoration(
            border: Border(right: BorderSide(color: paperMode ? ink : edge)),
          ),
          child: list,
        ),
        Expanded(child: panel),
      ],
    );
  }

  Widget _chatDropZone(Widget child) {
    final target = _dest('chat', here, tab: revision);
    return MetaData(
      key: const ValueKey('chat-drop-zone'),
      behavior: HitTestBehavior.opaque,
      metaData: target,
      child: ValueListenableBuilder(
        valueListenable: _drag.hover,
        child: child,
        builder: (_, hover, body) {
          final visible = hover != null && hover.zone == target;
          final tone = paperMode
              ? ink
              : hover?.problem == null
              ? blue
              : red;
          return Stack(
            fit: StackFit.expand,
            children: [
              body!,
              if (visible)
                IgnorePointer(
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: sheetTone.withValues(alpha: paperMode ? 1 : .93),
                      border: Border.all(color: tone, width: 2),
                    ),
                    alignment: Alignment.center,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            hover.problem == null ? I.paperclip : I.ban,
                            size: 35,
                            color: tone,
                          ),
                          gap,
                          txt(
                            hover.problem ??
                                (local
                                    ? '松开保存 ${hover.count} 个附件'
                                    : '松开发送 ${hover.count} 个附件'),
                            size: 18,
                            bold: true,
                            c: tone,
                          ),
                          tiny,
                          txt(
                            local
                                ? '保存到我的本地'
                                : '发送给 ${_chatName(target.owner)}',
                            bold: true,
                          ),
                          gap,
                          txt('支持一次拖入多个本地文件', c: sub, size: 12),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _avatar(J d, {bool selected = false}) {
    if (d['id'] == me['id']) {
      return Container(
        height: 42,
        width: 42,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(13),
          color: paperMode ? ink : null,
          gradient: paperMode
              ? null
              : const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xff479fff), Color(0xff155bdc)],
                ),
        ),
        child: const Icon(I.bookmark, color: onAccent, size: 22),
      );
    }
    final phone = isMobilePlatform(d['platform']);
    final tone = phone ? adaptive(0xff5054c6, 0xffbcb1ff) : blue;
    return Stack(
      children: [
        Container(
          width: 42,
          height: 42,
          decoration: box(
            color: selected
                ? sheetTone
                : tone.withValues(alpha: darkMode ? .15 : .1),
            r: 13,
            border: paperMode,
          ),
          child: Icon(
            phone ? I.smartphone : I.monitor,
            color: paperMode ? ink : tone,
            size: 21,
          ),
        ),
        Positioned(
          bottom: 0,
          right: 0,
          child: Semantics(
            label: d['online'] == true ? '在线' : '离线',
            child: Container(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: selected ? pale : sheetTone,
              ),
              padding: const EdgeInsets.all(2),
              child: statusDot(d['online'] == true),
            ),
          ),
        ),
      ],
    );
  }
}

String _clockTime(int millis) {
  final d = DateTime.fromMillisecondsSinceEpoch(millis);
  return '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
}

String _chatTime(int? millis) {
  if (millis == null) return '';
  final d = DateTime.fromMillisecondsSinceEpoch(millis);
  final now = DateTime.now();
  if (DateUtilsLocal.same(d, now)) return _clockTime(millis);
  if (DateUtilsLocal.same(d, DateTime(now.year, now.month, now.day - 1))) {
    return '昨天';
  }
  return '${d.month}/${d.day}';
}

class _MenuPosition extends SingleChildLayoutDelegate {
  const _MenuPosition(this.point);
  final Offset point;
  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen();
  @override
  Offset getPositionForChild(Size size, Size childSize) => Offset(
    point.dx.clamp(0.0, size.width - childSize.width),
    point.dy.clamp(0.0, size.height - childSize.height),
  );
  @override
  bool shouldRelayout(_MenuPosition oldDelegate) => point != oldDelegate.point;
}

class _Conversation extends StatefulWidget {
  const _Conversation({
    super.key,
    required this.host,
    required this.call,
    required this.peer,
    required this.latest,
    required this.split,
  });
  final _Workspace host;
  final Call call;
  final String peer;
  final J? latest;
  final bool split;
  @override
  State<_Conversation> createState() => _ConversationState();
}

class _ConversationState extends State<_Conversation> {
  _Workspace get host => widget.host;
  String get peer => widget.peer;
  bool get _local => peer == host.me['id'];
  bool get _desktop => host._desktop;
  bool get _dragOut => host._hasChatAction(ChatFileAction.dragOut);
  bool get _canReveal => host._hasChatAction(ChatFileAction.reveal);
  String get _revealHint => switch (host.me['platform']) {
    'Windows' => '在资源管理器中查看',
    'macOS' => '在 Finder 中显示',
    _ => '在文件管理器中查看',
  };
  late final _input = TextEditingController(text: host._chatDrafts[peer]);
  final _focus = FocusNode();
  final _scroll = ScrollController();
  final _answering = <String>{};
  final _retrying = <String>{};
  bool _pasting = false;
  bool _forwarding = false;
  bool _selecting = false, _selectionBusy = false;
  final _selectedIds = <String>{};
  late final VoidCallback _exitSelection = _endSelection;
  void _changeSelection(VoidCallback action) {
    if (mounted) setState(action);
  }

  int? _dragPointer;
  Offset? _dragPoint;
  _DraggedMessage? _currentDrag;
  OverlayEntry? _receiverOverlay;
  void _dismissReceiverOverlay() {
    _receiverOverlay?.remove();
    _receiverOverlay?.dispose();
    _receiverOverlay = null;
  }

  final _refreshIds = <String>{};
  bool get _online => host.device(peer)?['online'] == true;
  final _messages = <J>[];
  bool _library = false, _newer = false;
  String? _anchor;

  @override
  void initState() {
    super.initState();
    final request = host._nextLocation;
    if (request != null && request.$1 == peer) _anchor = request.$2;
    host._nextLocation = null;
  }

  bool _loading = false,
      _ready = false,
      _older = false,
      _again = false,
      _sending = false,
      _jump = false;
  String? _error;
  Record? _lastSeen;

  @override
  void dispose() {
    if (_library) host._libraryActive = false;
    _clearSelection();
    _dismissReceiverOverlay();
    _input.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _check();
  }

  @override
  void didUpdateWidget(_Conversation oldWidget) {
    super.didUpdateWidget(oldWidget);
    _check();
  }

  void _check() {
    if (_library ||
        _anchor != null && _ready ||
        ModalRoute.of(context)?.isCurrent != true ||
        const {
          AppLifecycleState.paused,
          AppLifecycleState.hidden,
          AppLifecycleState.detached,
        }.contains(WidgetsBinding.instance.lifecycleState)) {
      return;
    }
    final last = widget.latest;
    final revision = (
      last?['id'],
      last?['state'],
      last?['unread'],
      _online,
      Object.hashAll(
        host.tasks
            .where(_inThisChat)
            .map((t) => Object.hash(t['key'], t['state'], t['accepted'])),
      ),
      Object.hashAll(host.offers.where(_inThisChat).map((o) => o['offer'])),
    );
    // Avoid repeatedly transferring a page of long text when no messages changed.
    final pending =
        _online &&
        _messages.any((m) => m['kind'] == 'text' && m['state'] == 'sending');
    final changed = _lastSeen != revision;
    _lastSeen = revision;
    if (changed || pending && !_loading) _fetch();
  }

  bool _inThisChat(J task) =>
      task['chat'] == true &&
      (task['outgoing'] == true ? task['to'] == peer : task['from'] == peer);

  Future<void> _fetch({bool older = false, bool after = false}) async {
    final anchor = _anchor;
    if (anchor != null && _ready && !older && !after) return;
    if (_loading) {
      if (!older && !after) _again = true;
      return;
    }
    _loading = true;
    final unread = widget.latest?['unread'] as int? ?? 0;
    try {
      final locating = anchor != null && !older && !after;
      final result = await widget.call(locating ? 'chatLocate' : 'chatList', {
        'device': peer,
        if (locating) 'id': anchor,
        if (older) 'before': _messages.first['id'],
        if (after) 'after': _messages.last['id'],
      });
      if (!mounted) return;
      final rows = List<J>.from(result['messages']);
      if (locating || after) {
        if (locating && (rows.isEmpty || rows.last['id'] != anchor)) {
          throw const FormatException('原消息已删除或无法定位');
        }
        setState(() {
          _ready = true;
          _error = null;
          if (locating) _older = result['older'] == true;
          _newer = result['newer'] == true && rows.isNotEmpty;
          _messages.addAll(rows);
        });
        return;
      }
      // A retry or an attachment may be on an older, already loaded page.
      // Only refresh those pages while the corresponding rows can still change.
      final updates = <String, J>{};
      if (!older && rows.isNotEmpty) {
        for (
          int end = _messages.indexWhere((m) => m['id'] == rows.first['id']);
          end > 0;
          end -= 100
        ) {
          final start = end > 100 ? end - 100 : 0;
          final active = _messages
              .getRange(start, end)
              .any(
                (m) =>
                    _refreshIds.contains(m['id']) ||
                    _canCancel(m) ||
                    m['state'] == 'sending',
              );
          if (!active) continue;
          final page = await widget.call('chatList', {
            'device': peer,
            'before': _messages[end]['id'],
          });
          if (!mounted) return;
          for (final row in List<J>.from(page['messages'])) {
            updates[row['id']] = row;
          }
        }
      }
      setState(() {
        _ready = true;
        _error = null;
        if (older || _messages.isEmpty) _older = rows.length == 100;
        if (older) {
          _messages.insertAll(0, rows);
        } else if (rows.isNotEmpty) {
          if (updates.isNotEmpty) {
            for (int i = 0; i < _messages.length; i++) {
              _messages[i] = updates[_messages[i]['id']] ?? _messages[i];
            }
          }
          _refreshIds.removeAll(updates.keys);
          _refreshIds.removeAll(rows.map((row) => row['id']));
          final first = _messages.indexWhere(
            (m) => m['id'] == rows.first['id'],
          );
          if (first == -1) _older = rows.length == 100;
          _messages.replaceRange(first < 0 ? 0 : first, _messages.length, rows);
        } else {
          _messages.clear();
          _older = false;
        }
        if (_selecting) {
          _selectedIds.retainAll(_messages.map((m) => m['id'] as String));
          if (_messages.isEmpty) _clearSelection();
        }
      });
      if (unread > 0) unawaited(host.poll());
    } catch (e) {
      if (mounted) setState(() => _error = errorText(e));
    } finally {
      _loading = false;
      if (_again && mounted) {
        _again = false;
        unawaited(_fetch());
      }
    }
  }

  Future<void> _send(J data, {bool systemPicker = false}) async {
    if (_sending) return;
    final text = data['text'] as String?;
    if (text != null && text.trim().isEmpty) return;
    if (text != null && text.length > 8000) {
      host.info('单条消息不能超过 8000 个字符');
      return;
    }
    final drafts = host._chatDrafts;
    final id = peer;
    setState(() => _sending = true);
    final result = await host.run(
      systemPicker
          ? 'chatImport'
          : data['bytes'] != null
          ? 'chatPasteSend'
          : 'chatSend',
      {'device': id, ...data},
    );
    if (result != null && text != null && drafts[id] == text) drafts.remove(id);
    if (!mounted) return;
    setState(() => _sending = false);
    if (result == null || result['count'] == 0) return;
    if (_input.text == text) _input.clear();
    if (text != null) _focus.requestFocus();
    if (_anchor != null) {
      host._returnToLatest(peer);
    } else {
      await _fetch();
      if (mounted && _scroll.hasClients) _scroll.jumpTo(0);
    }
  }

  Future<void> _files() async {
    _focus.unfocus();
    if (host.chatOnly) {
      await _send({}, systemPicker: true);
      return;
    }
    final system = await host.popup<bool>(
      '发送给 ${host._chatName(peer)}',
      (ctx, _) => Column(
        children: [
          tile(
            I.filePlus,
            '从系统选择文件',
            '仅发送到当前会话，不放入共享目录',
            () => Navigator.pop(ctx, true),
          ),
          tile(
            I.folderOpen,
            '从共享目录选择',
            '浏览本机已共享的文件',
            () => Navigator.pop(ctx, false),
          ),
        ],
      ),
    );
    if (!mounted || system == null) return;
    if (system) {
      await _send({}, systemPicker: true);
      return;
    }
    final picked = await Navigator.push<List<J>>(
      context,
      CupertinoPageRoute(
        builder: (_) => _AttachmentPicker(
          call: widget.call,
          localId: host.me['id'],
          recipient: host._chatName(peer),
        ),
      ),
    );
    if (!mounted || picked == null || picked.isEmpty) return;
    await _send({'items': picked});
  }

  Future<void> _copy(String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) host.info('已复制到剪贴板');
    } catch (_) {
      if (mounted) host.info('无法访问系统剪贴板');
    }
  }

  Future<void> _answer(J message, bool accept) async {
    final id = message['id'] as String;
    if (_answering.contains(id)) return;
    setState(() => _answering.add(id));
    await host.run('answer', {'offer': message['offer'], 'accept': accept});
    if (!mounted) return;
    await _fetch();
    if (mounted) setState(() => _answering.remove(id));
  }

  Future<void> _retry(J message) async {
    final String id = message['id'];
    if (_retrying.contains(id) ||
        message['state'] != 'error' ||
        message['mine'] != true ||
        message['kind'] != 'text') {
      return;
    }
    setState(() => _retrying.add(id));
    await host.run('chatRetry', {'device': peer, 'id': id});
    if (!mounted) return;
    _refreshIds.add(id);
    await _fetch();
    if (mounted) setState(() => _retrying.remove(id));
  }

  bool _available(J m) =>
      m['kind'] == 'text' && m['state'] != 'error' ||
      m['state'] == 'complete' ||
      m['mine'] == true &&
          m['kind'] == 'file' &&
          !const {'error', 'cancelled', 'declined'}.contains(m['state']);

  Future<void> _forward(J m) => _forwardRows([m]);

  Future<void> _forwardRows(List<J> rows) async {
    if (_forwarding || rows.isEmpty || !rows.every(_available)) return;
    _forwarding = true;
    final from = peer;
    _focus.unfocus();
    try {
      final choice = await host._pickRecipients(
        rows,
        forwarding: true,
        allowOffline: true,
      );
      if (!mounted || peer != from) return;
      if (choice.action == 'add') {
        await host.addDevice();
        return;
      }
      if (choice.action != 'send' || choice.ids.isEmpty) return;
      final result = await host.run('chatForward', {
        'device': from,
        if (rows.length == 1)
          'id': rows.single['id']
        else
          'ids': [for (final row in rows) row['id']],
        'devices': choice.ids.toList(),
      });
      if (result == null || !mounted) return;
      final count = result['count'] as int? ?? 0;
      final failed = result['failed'] as int? ?? 0;
      if (_selecting && count > 0) setState(_clearSelection);
      host.info(
        failed > 0
            ? '已转发 $count 条，$failed 条失败'
            : rows.length == 1
            ? '已转发到 $count 个会话'
            : '已将 ${rows.length} 条消息转发到 ${choice.ids.length} 个会话',
      );
      if (choice.ids.contains(peer)) await _fetch();
    } finally {
      _forwarding = false;
    }
  }

  Future<void> _reveal(J m) async {
    await host.run('chatReveal', {'device': peer, 'id': m['id']});
  }

  Future<bool> _deleteRows(List<J> rows) async {
    if (rows.isEmpty) return false;
    final ids = rows.map((m) => m['id'] as String).toSet();
    final file = rows.any((m) => m['kind'] == 'file');
    final title = rows.length > 1
        ? '删除 ${rows.length} 条消息'
        : file
        ? '删除文件消息'
        : '删除消息';
    final detail = rows.length > 1
        ? _selectionSummary(rows)
        : file
        ? '「${rows.single['name']}」'
        : '这条消息';
    final note = file
        ? '将从本机删除$detail，清理不再使用的聊天附件并停止相关传输。其他会话、对方已收到的副本和另存文件会保留。'
        : '仅从本机删除$detail。对方已经收到的副本会保留。';
    if (!await host.confirm(title, note) || !mounted) return false;
    final result = await host.run('chatDelete', {
      'device': peer,
      if (ids.length == 1) 'id': ids.single else 'ids': ids.toList(),
    });
    if (!mounted || result == null) return false;
    setState(() {
      _clearSelection();
      _messages.removeWhere((v) => ids.contains(v['id']));
      _refreshIds.removeAll(ids);
    });
    if (ids.contains(_anchor)) {
      host._returnToLatest(peer);
    } else {
      await _fetch();
    }
    return true;
  }

  Future<void> _messageMenu(J m, Offset globalPosition) async {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final point = overlay.globalToLocal(globalPosition);
    final file = m['kind'] == 'file';
    final retry = !file && m['mine'] == true && m['state'] == 'error';
    final action = await showGeneralDialog<String>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '关闭消息菜单',
      barrierColor: host.wide
          ? const Color(0x00000000)
          : const Color(0x22000000),
      transitionDuration: reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 110),
      pageBuilder: (ctx, _, _) {
        final insets = MediaQuery.viewInsetsOf(ctx);
        final safe = MediaQuery.paddingOf(ctx);
        Widget option(IconData icon, String text, String action) => Hit(
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Icon(
                  icon,
                  size: 17,
                  color: paperMode
                      ? ink
                      : action == 'delete'
                      ? red
                      : blue,
                ),
                gap,
                Expanded(child: txt(text)),
              ],
            ),
          ),
          () => Navigator.pop(ctx, action),
        );
        return Padding(
          padding: safe + insets + const EdgeInsets.all(8),
          child: CustomSingleChildLayout(
            delegate: _MenuPosition(
              point - safe.topLeft - insets.topLeft - const Offset(8, 8),
            ),
            child: Container(
              width: 206,
              padding: const EdgeInsets.all(5),
              decoration: box(color: sheetTone).copyWith(
                boxShadow: paperMode
                    ? null
                    : const [
                        BoxShadow(
                          color: Color(0x240f2548),
                          blurRadius: 22,
                          offset: Offset(0, 5),
                        ),
                      ],
              ),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 7),
                      child: txt(when(m['at']), c: sub, size: 12),
                    ),
                    line,
                    if (!_library) option(I.listChecks, '多选', 'select'),
                    option(
                      I.star,
                      m['favorite'] == true ? '取消收藏' : '收藏',
                      'favorite',
                    ),
                    if (file &&
                        _canDragOut(m) &&
                        host.me['platform'] == 'Android') ...[
                      if (_isPhotoVideo(m)) option(I.images, '保存到相册', 'album'),
                      option(I.download, '保存到下载目录', 'downloads'),
                      option(I.share, '分享给其他应用', 'share'),
                    ],
                    if (!file) option(I.copy, '复制消息', 'copy'),
                    if (_available(m)) option(I.forward, '转发', 'forward'),
                    if (file &&
                        _canReveal &&
                        (m['mine'] == true || m['state'] == 'complete'))
                      option(I.folderOpen, _revealHint, 'reveal'),
                    if (retry) option(I.refreshCw, '重试发送', 'retry'),
                    line,
                    option(I.trash2, '删除', 'delete'),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
    if (!mounted) return;
    if (action == 'select') _beginSelection(m);
    if (action == 'favorite') await _favorite(m);
    if (action == 'album' || action == 'downloads' || action == 'share') {
      await host._exportChat(m, action!);
    }
    if (action == 'copy') await _copy(m['text']);
    if (action == 'forward') await _forward(m);
    if (action == 'reveal') await _reveal(m);
    if (action == 'retry') await _retry(m);
    if (action == 'delete') await _deleteRows([m]);
  }

  Widget _more(J m) => Builder(
    builder: (anchor) => iconBtn(I.ellipsis, '消息操作', () {
      final box = anchor.findRenderObject() as RenderBox;
      _messageMenu(m, box.localToGlobal(box.size.center(Offset.zero)));
    }, small: true),
  );

  Widget _attachment(J m) {
    final mine = m['mine'] == true;
    final waiting = !mine && m['state'] == 'waiting' && m['offer'] != null;
    final canOpen = mine || m['state'] == 'complete';
    final t = {...m, 'total': m['total'] ?? m['size'] ?? 0};
    final stats = _TransferStats([t]);
    final busy = _answering.contains(m['id']);
    final pending = host._pendingCancels.contains(m['key']);
    final status = switch (m['state']) {
      'sending' => _online ? '正在发送' : '等待设备上线',
      'waiting' => mine ? (_online ? '等待对方接收' : '等待设备上线') : '待接收',
      'running' => mine ? '正在发送' : '正在接收',
      'reconnecting' => _awaitingPeer(t) ? '等待上线 · 上线后自动发送' : '断线重连中 · 连接后自动续传',
      'complete' => mine && !_local ? '对方已接收' : '已保存',
      'declined' => mine ? '对方已拒绝' : '已拒绝',
      'cancelled' => '已取消',
      'error' => '传输失败',
      _ => '文件',
    };
    void open() => _openChatFile(m);
    final media = canOpen && _isPhotoVideo(m);
    final preview =
        canOpen &&
        thumbnailKind(m['name']) != null &&
        chatFileType(m['name']) != 'code';
    final title = Row(
      children: [
        if (!media)
          if (preview)
            _ChatThumb(
              host: host,
              row: m,
              size: 52,
              progress: stats.active ? stats.fraction : null,
            )
          else
            FileArt(
              m,
              size: 44,
              progress: stats.active ? stats.fraction : null,
            ),
        if (media && stats.active)
          FileArt(m, size: 32, progress: stats.fraction),
        if (!media || stats.active) gap,
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              txt(m['name'], bold: true, lines: 2),
              tiny,
              txt(bytes(m['size']), size: 12, c: sub),
            ],
          ),
        ),
      ],
    );
    final icon = switch (m['state']) {
      'complete' => I.circleCheck,
      'error' => I.circleAlert,
      'reconnecting' => _awaitingPeer(t) ? I.clock : I.refreshCw,
      'cancelled' || 'declined' => I.circleX,
      'running' => mine ? I.arrowUp : I.arrowDown,
      _ => I.clock,
    };
    final card = Container(
      width: media ? 288 : 338,
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 9),
      decoration: box(color: mine ? pale : sheetTone, r: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (media) ...[
            AspectRatio(
              aspectRatio: chatFileType(m['name']) == 'video' ? 16 / 9 : 1.42,
              child: _ChatThumb(host: host, row: m, size: 260, inline: true),
            ),
            gap,
          ],
          title,
          if (stats.active) ...[
            gap,
            if (stats.total > 0) bar(stats.fraction),
            tiny,
            Text(stats.progress, style: style(12, sub)),
          ],
          gap,
          line,
          Row(
            children: [
              Icon(icon, size: 15, color: paperMode ? ink : stats.color),
              tiny,
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 9),
                  child: Text(
                    busy
                        ? '正在处理'
                        : pending
                        ? '正在取消'
                        : status,
                    style: style(12, stats.color),
                  ),
                ),
              ),
              if (!_selecting && m['key'] != null && _canCancel(t) && !waiting)
                host._cancelButton([t], host._chatName(peer)),
              if (!_selecting && _canReveal && canOpen)
                iconBtn(
                  I.folderOpen,
                  _revealHint,
                  () => _reveal(m),
                  small: true,
                  c: blue,
                ),
              if (!_selecting && _available(m))
                iconBtn(
                  I.forward,
                  '转发',
                  () => _forward(m),
                  small: _desktop,
                  c: blue,
                ),
              if (!_selecting && canOpen && !_desktop) _more(m),
              if (!_selecting && waiting && !busy) ...[
                iconBtn(
                  I.x,
                  '拒绝',
                  () => _answer(m, false),
                  small: _desktop,
                  c: red,
                ),
                iconBtn(
                  I.download,
                  '接收',
                  () => _answer(m, true),
                  small: _desktop,
                  c: blue,
                ),
              ],
            ],
          ),
        ],
      ),
    );
    return GestureDetector(
      onLongPress: () => _beginSelection(m),
      onSecondaryTapUp: (e) => _messageMenu(m, e.globalPosition),
      child: canOpen ? Hit(card, open, hint: '打开文件', radius: 14) : card,
    );
  }

  Widget _delivery(J m) {
    final failed = m['state'] == 'error';
    final pending = _retrying.contains(m['id']);
    final status = pending
        ? '正在重试'
        : switch (m['state']) {
            'sending' => _online ? '发送中' : '等待上线',
            'sent' => _local ? '已保存' : '已送达',
            'error' => '发送失败',
            _ => '',
          };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        txt(_clockTime(m['at']), size: 11, c: sub),
        if (status.isNotEmpty) ...[
          tiny,
          Icon(
            failed
                ? I.circleAlert
                : m['state'] == 'sent'
                ? I.checkCheck
                : I.clock,
            size: 13,
            color: failed ? red : sub,
          ),
          tiny,
          Flexible(child: txt(status, size: 11, c: failed ? red : sub)),
        ],
        if (!_selecting && failed && !pending)
          iconBtn(I.refreshCw, '重试发送', () => _retry(m), small: true, c: blue),
      ],
    );
  }

  Widget _message(J m, J? previous, J? next, double width) {
    final mine = m['mine'] == true;
    final file = m['kind'] == 'file';
    final date = DateTime.fromMillisecondsSinceEpoch(m['at']);
    bool sameDay(J v) =>
        DateUtilsLocal.same(date, DateTime.fromMillisecondsSinceEpoch(v['at']));
    bool joined(J? v) =>
        v != null &&
        sameDay(v) &&
        v['mine'] == m['mine'] &&
        v['kind'] == m['kind'] &&
        v['state'] == m['state'] &&
        (v['at'] - m['at']).abs() < 120000 &&
        !file &&
        m['state'] != 'error';
    final stamp =
        previous == null ||
        !sameDay(previous) ||
        m['at'] - previous['at'] >= 1800000;
    final last = !joined(next);
    const rounded = Radius.circular(15);
    const tail = Radius.circular(5);
    final bubble = GestureDetector(
      onLongPress: () => _beginSelection(m),
      onSecondaryTapUp: (e) => _messageMenu(m, e.globalPosition),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
        decoration: BoxDecoration(
          color: mine ? (paperMode ? ink : actionFill) : sheetTone,
          border: mine ? null : Border.all(color: paperMode ? ink : edge),
          borderRadius: BorderRadius.only(
            topLeft: rounded,
            topRight: rounded,
            bottomLeft: !mine && last ? tail : rounded,
            bottomRight: mine && last ? tail : rounded,
          ),
        ),
        child: file
            ? const SizedBox.shrink()
            : ChatMessageText(
                text: m['text'] ?? '',
                mine: mine,
                open: (url) => host.run('openWebLink', {
                  'url': url,
                  'dark': darkMode,
                  'eink': paperMode,
                }),
              ),
      ),
    );
    final content = Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: (width * (host.wide ? .78 : .94)).clamp(0, 640),
        ),
        child: Column(
          crossAxisAlignment: mine
              ? CrossAxisAlignment.end
              : CrossAxisAlignment.start,
          children: [
            if (_selecting)
              file ? _attachment(m) : bubble
            else if (file)
              _draggableMessage(m, _attachment(m))
            else
              Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  if (mine) _more(m),
                  Flexible(child: _draggableMessage(m, bubble)),
                  if (!mine) _more(m),
                ],
              ),
            if (last) ...[
              const SizedBox(height: 4),
              if (mine && !file)
                _delivery(m)
              else
                txt(_clockTime(m['at']), size: 11, c: sub),
            ],
          ],
        ),
      ),
    );
    return Column(
      children: [
        if (stamp)
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 10, 8, 18),
            child: Row(
              children: [
                Expanded(child: line),
                gap,
                txt(when(m['at']), size: 12, c: sub),
                gap,
                Expanded(child: line),
              ],
            ),
          ),
        if (_selecting) _selectionRow(m, content) else content,
        if (m['favorite'] == true)
          Align(
            alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
            child: Icon(
              I.star,
              size: 14,
              color: paperMode ? ink : blue,
              semanticLabel: '已收藏',
            ),
          ),
        SizedBox(height: last ? 14 : 4),
      ],
    );
  }

  Widget _history() {
    if (_error != null && _messages.isEmpty) {
      return Center(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              txt(_error!, lines: 2, c: sub),
              gap,
              button(I.refreshCw, '重新加载消息', _fetch),
            ],
          ),
        ),
      );
    }
    if (!_ready) {
      return Center(
        child: CupertinoActivityIndicator(color: sub, animating: !reduceMotion),
      );
    }
    if (_messages.isEmpty) {
      if (_local) return _savedEmpty(host._hasChatAction(ChatFileAction.drop));
      return Center(
        child: SingleChildScrollView(
          child: host.empty(
            I.messageCircle,
            '还没有消息',
            host._hasChatAction(ChatFileAction.drop)
                ? '将文件拖到这里发送。离线时会等待设备上线。'
                : '可以发送文字或文件。离线时会等待设备上线。',
          ),
        ),
      );
    }
    final jobs = {
      for (final task in host.tasks.where(_inThisChat))
        (task['outgoing'] == true ? task['key'] : task['receipt']): task,
    };
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final padding = EdgeInsets.symmetric(
          horizontal: width > 600 ? 28 : 12,
          vertical: 8,
        );
        Widget tile(int at) {
          if (at < 0) {
            return Center(
              child: Hit(
                Padding(
                  padding: const EdgeInsets.all(14),
                  child: txt('查看更早消息', size: 12, c: blue),
                ),
                () => _fetch(older: true),
              ),
            );
          }
          final message = _messages[at];
          final task = jobs[message['id']];
          return _message(
            task == null
                ? message
                : {
                    ...message,
                    'key': task['key'],
                    'state': _isMoving(task) ? 'running' : task['state'],
                    'done': task['done'],
                    'total': task['total'],
                    'speed': task['speed'],
                  },
            at > 0 ? _messages[at - 1] : null,
            at + 1 < _messages.length ? _messages[at + 1] : null,
            width,
          );
        }

        if (_anchor != null) return _locatedHistory(tile, padding);
        return Stack(
          children: [
            NotificationListener<ScrollNotification>(
              onNotification: (event) {
                final far = event.metrics.pixels > 200;
                if (_jump != far) setState(() => _jump = far);
                return false;
              },
              child: ListView.builder(
                controller: _scroll,
                reverse: true,
                padding: padding,
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                itemCount: _messages.length + (_older ? 1 : 0),
                itemBuilder: (context, index) =>
                    tile(_messages.length - 1 - index),
              ),
            ),
            if (_jump)
              Positioned(
                bottom: 12,
                right: 14,
                child: button(
                  I.arrowDown,
                  '回到最新',
                  () => _scroll.jumpTo(0),
                  compact: true,
                ),
              ),
            if (_error != null)
              Align(
                alignment: Alignment.topCenter,
                child: button(I.refreshCw, '刷新消息', _fetch, compact: true),
              ),
          ],
        );
      },
    );
  }

  Future<void> _paste({Uint8List? inserted, String? mime}) async {
    if (_pasting || _sending) return;
    _pasting = true;
    final source = peer;
    final before = _input.value;
    try {
      final data = inserted != null
          ? <String, dynamic>{
              'bytes': inserted,
              'name':
                  '粘贴图片.${mime == 'image/jpeg' ? 'jpg' : mime?.split('/').last ?? 'png'}',
            }
          : await widget.call('chatPasteRead', {});
      if (!mounted || peer != source) return;
      if (data['text'] case final String str) {
        if (before.text != _input.text) {
          host.info('文字已更改，请重新粘贴');
          return;
        }
        final range = before.selection.isValid
            ? before.selection
            : TextSelection.collapsed(offset: before.text.length);
        final updated = before.text.replaceRange(range.start, range.end, str);
        _input.value = TextEditingValue(
          text: updated,
          selection: TextSelection.collapsed(offset: range.start + str.length),
        );
        host._chatDrafts[peer] = updated;
        _focus.requestFocus();
        return;
      }
      final bytes = data['bytes'];
      if (bytes is! Uint8List || bytes.isEmpty || data['name'] is! String) {
        host.info('请先复制图片或文字');
        return;
      }
      if (bytes.length > 12 * 1024 * 1024) {
        host.info('图片超过 12 MiB，请改用附件发送');
        return;
      }
      _focus.unfocus();
      final save = await host.popup<bool>(
        _local ? '保存到我的本地' : '发送给 ${host._chatName(peer)}',
        (ctx, _) => ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 330),
          child: Image.memory(
            bytes,
            fit: BoxFit.contain,
            cacheWidth: 880,
            errorBuilder: (_, _, _) => txt('图片预览不可用', c: red),
          ),
        ),
        footer: (ctx, _) => Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            iconBtn(I.x, '取消', () => Navigator.pop(ctx, false)),
            iconBtn(
              _local ? I.check : I.send,
              _local ? '保存图片' : '发送图片',
              () => Navigator.pop(ctx, true),
              c: blue,
            ),
          ],
        ),
      );
      if (mounted && peer == source && save == true) {
        await _send({'bytes': bytes, 'name': data['name']});
      }
    } catch (e) {
      if (mounted) host.info(errorText(e));
    } finally {
      _pasting = false;
    }
  }

  Widget _entryField(bool desktop, bool compact) => Focus(
    onKeyEvent: (_, event) {
      if (event is KeyDownEvent &&
          !kIsWeb &&
          ((event.logicalKey == LogicalKeyboardKey.keyV &&
                  host._commandPressed) ||
              (event.logicalKey == LogicalKeyboardKey.insert &&
                  HardwareKeyboard.instance.isShiftPressed))) {
        unawaited(_paste());
        return KeyEventResult.handled;
      }
      if (!_desktop ||
          event is! KeyDownEvent ||
          event.logicalKey != LogicalKeyboardKey.enter ||
          HardwareKeyboard.instance.isShiftPressed ||
          !_input.value.composing.isCollapsed) {
        return KeyEventResult.ignored;
      }
      _send({'text': _input.text});
      return KeyEventResult.handled;
    },
    child: CupertinoTextField(
      controller: _input,
      focusNode: _focus,
      contextMenuBuilder: (ctx, editable) {
        final actions = editable.contextMenuButtonItems;
        return CupertinoAdaptiveTextSelectionToolbar.buttonItems(
          anchors: editable.contextMenuAnchors,
          buttonItems: [
            for (final action in actions)
              if (kIsWeb || action.type != ContextMenuButtonType.paste) action,
            if (!kIsWeb)
              ContextMenuButtonItem(
                label: '粘贴',
                onPressed: () {
                  editable.hideToolbar();
                  unawaited(_paste());
                },
              ),
          ],
        );
      },
      contentInsertionConfiguration: !_desktop && !kIsWeb
          ? ContentInsertionConfiguration(
              allowedMimeTypes: const [
                'image/png',
                'image/jpeg',
                'image/gif',
                'image/webp',
                'image/bmp',
              ],
              onContentInserted: (content) {
                final data = content.data;
                if (data != null) {
                  unawaited(_paste(inserted: data, mime: content.mimeType));
                } else {
                  unawaited(_paste());
                }
              },
            )
          : null,
      onChanged: (value) {
        if (value.isEmpty) {
          host._chatDrafts.remove(peer);
        } else {
          host._chatDrafts[peer] = value;
        }
      },
      placeholder: _local ? '记录文字…' : '输入消息',
      placeholderStyle: style(15, sub),
      cursorColor: blue,
      keyboardAppearance: darkMode ? Brightness.dark : Brightness.light,
      minLines: desktop ? 2 : 1,
      maxLines: compact ? 1 : 4,
      keyboardType: TextInputType.multiline,
      textInputAction: TextInputAction.newline,
      style: style(15),
      padding: EdgeInsets.symmetric(
        horizontal: desktop ? 9 : 6,
        vertical: desktop ? 8 : 12,
      ),
      decoration: null,
    ),
  );

  Widget _sendControl(bool desktop) => ValueListenableBuilder(
    valueListenable: _input,
    builder: (_, value, _) {
      final length = value.text.length;
      final over = length > 8000;
      final ready = !_sending && !over && value.text.trim().isNotEmpty;
      final foreground = ready ? onAccent : sub;
      final hint = over ? '消息超过 8000 个字符' : (_local ? '保存消息' : '发送消息');
      return hoverTip(
        hint,
        Hit(
          Container(
            height: desktop ? 38 : 44,
            width: desktop ? 42 : 44,
            decoration: box(
              color: ready ? (paperMode ? ink : actionFill) : mist,
              border: paperMode || !ready,
              r: 10,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (_sending)
                  CupertinoActivityIndicator(
                    color: sub,
                    animating: !reduceMotion,
                    radius: 8,
                  )
                else
                  Icon(
                    over ? I.circleAlert : (_local ? I.check : I.send),
                    size: desktop ? 16 : 19,
                    color: over ? red : foreground,
                  ),
              ],
            ),
          ),
          ready ? () => _send({'text': value.text}) : null,
          hint: hint,
        ),
      );
    },
  );

  Widget _counter() => ValueListenableBuilder(
    valueListenable: _input,
    builder: (_, value, _) {
      final n = value.text.length;
      if (n < 7600) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.only(right: 9),
        child: txt('$n / 8000', size: 12, c: n > 8000 ? red : sub),
      );
    },
  );

  Widget _composer(bool compact, double width) {
    final desktop = host.wide && !compact;
    final attach = iconBtn(
      I.paperclip,
      _local ? '保存文件' : '发送文件',
      _sending ? null : _files,
      c: blue,
      small: desktop,
    );
    final entry = _entryField(desktop, compact);
    final paste = iconBtn(
      I.clipboardPaste,
      '粘贴图片或文字',
      _sending ? null : () => _paste(),
      small: desktop,
      c: blue,
    );
    final send = _sendControl(desktop);
    final body = desktop
        ? Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              entry,
              Row(
                children: [
                  attach,
                  if (!kIsWeb) paste,
                  if (_desktop && width > 490)
                    Expanded(
                      child: ValueListenableBuilder(
                        valueListenable: _input,
                        builder: (_, value, _) => value.text.length >= 7600
                            ? const SizedBox.shrink()
                            : Align(
                                alignment: Alignment.centerRight,
                                child: Padding(
                                  padding: const EdgeInsets.only(right: 14),
                                  child: txt(
                                    _local
                                        ? 'Enter 保存  ·  Shift + Enter 换行'
                                        : 'Enter 发送  ·  Shift + Enter 换行',
                                    size: 11,
                                    c: sub,
                                  ),
                                ),
                              ),
                      ),
                    )
                  else
                    const Spacer(),
                  _counter(),
                  send,
                ],
              ),
            ],
          )
        : Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  attach,
                  if (!kIsWeb) paste,
                  Expanded(child: entry),
                  Padding(padding: const EdgeInsets.all(2), child: send),
                ],
              ),
              Align(alignment: Alignment.centerRight, child: _counter()),
            ],
          );
    return AnimatedBuilder(
      animation: _focus,
      builder: (_, child) => Container(
        margin: EdgeInsets.fromLTRB(
          desktop ? 18 : 10,
          compact ? 3 : 6,
          desktop ? 18 : 10,
          desktop
              ? 16
              : compact
              ? 3
              : 9,
        ),
        padding: desktop
            ? const EdgeInsets.fromLTRB(8, 6, 8, 8)
            : const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: sheetTone,
          borderRadius: BorderRadius.circular(15),
          border: Border.all(
            color: paperMode
                ? ink
                : _focus.hasFocus
                ? blue
                : edge,
          ),
          boxShadow: paperMode
              ? null
              : const [
                  BoxShadow(
                    color: Color(0x080d2540),
                    blurRadius: 12,
                    offset: Offset(0, 3),
                  ),
                ],
        ),
        child: child,
      ),
      child: body,
    );
  }

  Widget _heading(J d, bool compact, double width) {
    final online = d['online'] == true;
    final status = _local
        ? '仅保存在本机'
        : online
        ? '${host.label(d)} · ${d['platform']}'
        : '离线 · 上线后自动发送';
    return Container(
      color: sheetTone,
      padding: EdgeInsets.fromLTRB(
        widget.split ? 18 : 0,
        compact ? 0 : 10,
        8,
        compact ? 0 : 10,
      ),
      child: Row(
        children: [
          if (!widget.split) iconBtn(I.chevronLeft, '返回', host.back),
          // On a narrow screen keep the name and the distinguishing device
          // suffix visible alongside the clipboard and library actions.
          if (!compact && width >= 390) ...[host._avatar(d), gap],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                host._chatTitle(d, large: true),
                if (!compact) ...[
                  const SizedBox(height: 2),
                  txt(
                    status,
                    size: 12,
                    c: _local || online
                        ? sub
                        : adaptive(0xff965909, 0xffffc779),
                  ),
                ],
              ],
            ),
          ),
          KeyedSubtree(
            key: const ValueKey('chat-library-open'),
            child: iconBtn(
              I.folderOpen,
              '聊天文件',
              () => _toggleLibrary(true),
              small: width < 390,
            ),
          ),
          if (!_local && online)
            iconBtn(
              I.clipboard,
              '获取剪贴板',
              () => host._pullClipboard(peer),
              small: width < 360,
            ),
          iconBtn(
            I.ellipsis,
            '会话选项',
            () => host._chatOptions(peer),
            small: width < 360,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final d = host.device(peer);
      if (d == null) return const SizedBox.shrink();
      if (_library) return _libraryPanel();
      final compact = constraints.maxHeight < 360;
      final width = constraints.maxWidth;
      return PopScope(
        canPop: !_selecting,
        child: ColoredBox(
          color: paperMode ? white : canvasTone,
          child: Column(
            children: [
              if (constraints.maxHeight > 148) ...[
                if (_selecting)
                  _selectionHeader(compact)
                else
                  _heading(d, compact, width),
                line,
                if (_anchor != null && !_selecting) _locationBar(),
              ],
              Expanded(child: SizedBox.expand(child: _history())),
              if (_selecting)
                _selectionActions(width)
              else
                _composer(compact, width),
            ],
          ),
        ),
      );
    },
  );
}

// The selection stays local to this route. Switching folders cannot retarget a send.
class _AttachmentPicker extends StatefulWidget {
  const _AttachmentPicker({
    required this.call,
    required this.localId,
    required this.recipient,
  });
  final Call call;
  final String localId, recipient;
  @override
  State<_AttachmentPicker> createState() => _AttachmentPickerState();
}

class _AttachmentPickerState extends State<_AttachmentPicker> {
  final _picked = <String, J>{};
  List<J> _files = [];
  String _path = '';
  String? _error;
  bool _loading = false;
  int _version = 0;

  @override
  void initState() {
    super.initState();
    _load('');
  }

  Future<void> _load(String path) async {
    final version = ++_version;
    setState(() {
      _path = path;
      _error = null;
      _loading = true;
    });
    try {
      final result = await widget.call('list', {
        'device': widget.localId,
        'path': path,
      });
      if (!mounted || version != _version) return;
      _files = List<J>.from(result['entries'])
        ..sort((a, b) {
          if (a['dir'] != b['dir']) return a['dir'] ? -1 : 1;
          return (a['name'] as String).toLowerCase().compareTo(
            (b['name'] as String).toLowerCase(),
          );
        });
    } catch (e) {
      _error = errorText(e);
    } finally {
      if (mounted && version == _version) setState(() => _loading = false);
    }
  }

  void _up() {
    final slash = _path.lastIndexOf('/');
    _load(slash == -1 ? '' : _path.substring(0, slash));
  }

  Widget _row(J item) {
    final String path = item['path'];
    final folder = item['dir'] == true;
    final checked = _picked.containsKey(path);
    return DecoratedBox(
      decoration: box(
        color: checked ? pale : white,
        border: checked && paperMode,
      ),
      child: Hit(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
          child: Row(
            children: [
              FileArt(item),
              gap,
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    txt(item['name'], bold: true, lines: 2),
                    if (!folder) txt(bytes(item['size']), c: sub, size: 12),
                  ],
                ),
              ),
              gap,
              Icon(
                folder
                    ? I.chevronRight
                    : checked
                    ? I.circleCheck
                    : I.circle,
                color: checked ? blue : sub,
                size: 20,
              ),
            ],
          ),
        ),
        () {
          if (folder) {
            _load(path);
          } else if (!checked && _picked.length >= 40) {
            return;
          } else {
            setState(() {
              if (checked) {
                _picked.remove(path);
              } else {
                _picked[path] = item;
              }
            });
          }
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _path.isEmpty,
    onPopInvokedWithResult: (popped, _) {
      if (!popped) _up();
    },
    child: CupertinoPageScaffold(
      child: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 700),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Column(
                children: [
                  Row(
                    children: [
                      iconBtn(I.x, '关闭', () => Navigator.pop(context)),
                      Expanded(
                        child: txt(
                          '发送给 ${widget.recipient}',
                          bold: true,
                          size: 17,
                        ),
                      ),
                    ],
                  ),
                  Row(
                    children: [
                      iconBtn(I.arrowUp, '上级目录', _path.isEmpty ? null : _up),
                      Expanded(
                        child: txt(
                          _path.isEmpty ? '本机共享目录' : _path,
                          bold: true,
                        ),
                      ),
                      iconBtn(
                        I.refreshCw,
                        '刷新',
                        _loading ? null : () => _load(_path),
                      ),
                    ],
                  ),
                  line,
                  Expanded(
                    child: _loading
                        ? Center(
                            child: CupertinoActivityIndicator(
                              color: sub,
                              animating: !reduceMotion,
                            ),
                          )
                        : _error != null
                        ? Center(child: Text(_error!, style: style(13, red)))
                        : _files.isEmpty
                        ? Center(child: txt('文件夹为空', c: sub))
                        : ListView.builder(
                            key: ValueKey(_path),
                            itemCount: _files.length,
                            itemBuilder: (_, i) => _row(_files[i]),
                          ),
                  ),
                  line,
                  gap,
                  Row(
                    children: [
                      if (_picked.isNotEmpty)
                        iconBtn(I.x, '清空选择', () => setState(_picked.clear)),
                      Expanded(
                        child: txt(
                          '已选 ${_picked.length} / 40',
                          c: sub,
                          size: 13,
                        ),
                      ),
                      if (_picked.isNotEmpty)
                        button(
                          I.send,
                          '发送',
                          () => Navigator.pop(context, _picked.values.toList()),
                          primary: true,
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
