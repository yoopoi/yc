part of '../main.dart';

// Chat is the only root route. Pairing, connection and display controls stay
// in dialogs, so a device event cannot switch to a different application page.
class _Messenger extends Workspace {
  const _Messenger({required super.call});
  @override
  State<Workspace> createState() => _MessengerState();
}

class _MessengerState extends _Workspace {
  @override
  void initState() {
    here = (page: 'chat', device: '', path: '');
    super.initState();
  }

  @override
  void go(String next, {String? id, String path = '', bool record = true}) {
    if (next == 'network') {
      _networkOptions();
      return;
    }
    if (next != 'chat' && next != 'detail' && next != 'devices') return;
    if (id != null && id != me['id'] && device(id)?['paired'] != true) {
      info('请先配对这台设备');
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    _drag.clear();
    setState(() {
      here = (page: 'chat', device: id ?? '', path: '');
      query = '';
      search.clear();
      revision++;
    });
  }

  @override
  void back() {
    if (_closeEmoji != null) {
      _closeEmoji!();
    } else if (_cancelMessageSelection != null) {
      _cancelMessageSelection!();
    } else if (query.isNotEmpty || searchFocus.hasFocus) {
      searchFocus.unfocus();
      search.clear();
      setState(() => query = '');
    } else if (!wide && here.device.isNotEmpty) {
      go('chat');
    }
  }

  @override
  bool shortcut(KeyEvent event) {
    if (!mounted ||
        event is! KeyDownEvent ||
        devices.isEmpty ||
        ModalRoute.of(context)?.isCurrent != true) {
      return false;
    }
    if (searchFocus.hasFocus && _composing(search)) return false;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (_drag.hover.value != null) {
        _drag.clear();
      } else {
        back();
      }
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyF && _commandPressed) {
      if (_libraryActive) return false;
      _globalSearch();
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.f5) {
      refresh();
      return true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    MediaQuery.platformBrightnessOf(context);
    if (devices.isEmpty) return super.build(context);
    wide = MediaQuery.sizeOf(context).width >= 720;
    if (wide && here.device.isEmpty) {
      here = (page: 'chat', device: me['id'] as String, path: '');
    }
    return PopScope(
      canPop:
          (wide || here.device.isEmpty) &&
          query.isEmpty &&
          _closeEmoji == null &&
          _cancelMessageSelection == null,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) back();
      },
      child: CupertinoPageScaffold(
        backgroundColor: sheetTone,
        child: SafeArea(
          child: Stack(
            fit: StackFit.expand,
            children: [
              Column(
                children: [
                  if (_sharedFiles.isNotEmpty && !_handlingShared)
                    tile(
                      I.share,
                      '继续分享',
                      '${_sharedFiles.length} 个文件待选择会话',
                      () => _sendSharedFiles(retry: true),
                    ),
                  Expanded(child: chat()),
                ],
              ),
              if (notice != null && _drag.hover.value == null)
                Positioned(
                  left: 16,
                  right: 16,
                  bottom: wide ? 146 : 80,
                  child: Center(
                    child: Hit(
                      Container(
                        constraints: const BoxConstraints(maxWidth: 440),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 12,
                        ),
                        decoration: box(color: ink, border: false),
                        child: txt(
                          notice!,
                          c: paperMode ? onAccent : white,
                          lines: 3,
                        ),
                      ),
                      () => setState(() => notice = null),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

extension _MessengerActions on _Workspace {
  Future<void> _networkOptions() => popup<void>(
    '连接方式',
    (_, _) => SizedBox(height: 480, child: connections()),
    watchDevices: true,
  );

  Future<void> _preferences() async {
    final action = await popup<String>(
      '设置',
      (ctx, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          tile(
            I.monitorSmartphone,
            '本机名称',
            me['name'],
            () => Navigator.pop(ctx, 'name'),
          ),
          tile(I.network, '连接方式', network, () => Navigator.pop(ctx, 'network')),
          if (state.containsKey('mcpMode'))
            tile(I.plug, 'AI 助手 · MCP', switch (state['mcpMode']) {
              'read' => '只读',
              'write' => '允许读取和发送',
              _ => '已关闭',
            }, () => Navigator.pop(ctx, 'mcp')),
          line,
          _appearance(),
          toggle(
            I.bookOpen,
            '墨水屏模式',
            '黑白高对比，减少屏幕刷新',
            state['eink'] == true,
            (v) => toggleDisplay('eink', v),
          ),
          toggle(
            I.batteryCharging,
            '省电模式',
            '降低空闲时的发现和刷新频率',
            state['powerSave'] == true,
            (v) => toggleDisplay('powerSave', v),
          ),
          if (state['chatRoot'] is String) ...[
            line,
            tile(
              I.folderOpen,
              '复制聊天目录',
              '本机消息与附件的保存位置',
              () => Navigator.pop(ctx, 'path'),
            ),
          ],
          gap,
          Center(child: txt('硬传   0.4.0', size: 12, c: sub)),
        ],
      ),
      watchDevices: true,
    );
    if (!mounted) return;
    if (action == 'network') await _networkOptions();
    if (action == 'mcp') await _mcpPreferences();
    if (action == 'name') {
      final name = await input('本机名称', '输入名称', initial: me['name']);
      if (name != null && mounted) await run('name', {'name': name});
    }
    if (action == 'path') {
      await Clipboard.setData(ClipboardData(text: state['chatRoot']));
      if (mounted) info('已复制聊天目录');
    }
  }

  Future<void> _mcpPreferences() async {
    final mode = await popup<String>(
      'AI 助手 · MCP',
      (ctx, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.all(10),
            child: Text(
              '此权限适用于当前 Windows 账户下的本机程序。仅在信任所用的 AI 客户端时开启。关闭后会断开本机接口，已排队的任务仍会继续。',
              style: style(13, sub),
            ),
          ),
          for (final option in const [
            ('off', '关闭', '不允许通过 MCP 使用硬传'),
            ('read', '只读', '查看设备、会话内容、附件信息和进度'),
            ('write', '允许读取和发送', '还可保存笔记，或将本机文件和消息发给已配对设备，无需逐次批准'),
          ])
            tile(
              state['mcpMode'] == option.$1 ? I.circleCheck : I.circle,
              option.$2,
              option.$3,
              () => Navigator.pop(ctx, option.$1),
            ),
        ],
      ),
    );
    if (mode != null && mounted && mode != state['mcpMode']) {
      await run('mcpAccess', {'mode': mode}, '已更新 MCP 权限');
    }
  }

  List<Widget> _contactActions(BuildContext ctx, String id) => [
    tile(
      I.pencil,
      '修改设备名称',
      device(id)?['pendingName'] == null
          ? null
          : '等待同步 · ${device(id)?['pendingName']}',
      () => Navigator.pop(ctx, 'rename'),
    ),
    tile(
      I.trash2,
      '删除好友',
      null,
      () => Navigator.pop(ctx, 'remove'),
      color: red,
    ),
  ];

  Future<void> _contactMenu(String id) async {
    if (id == me['id'] || device(id)?['paired'] != true) return;
    final action = await popup<String>(
      _chatName(id),
      (ctx, _) => Column(
        mainAxisSize: MainAxisSize.min,
        children: _contactActions(ctx, id),
      ),
    );
    if (mounted) await _editContact(id, action);
  }

  Future<void> _editContact(String id, String? action) async {
    final contact = device(id);
    if (contact == null || contact['paired'] != true || id == me['id']) return;
    if (action == 'rename') {
      final name = await input(
        '修改设备名称',
        '输入新名称',
        initial: contact['pendingName'] ?? contact['name'],
        note: '会更改对方在硬传中的设备名称，所有连接它的设备都能看到。离线时将在重连后同步。',
      );
      if (!mounted ||
          name == null ||
          name == (contact['pendingName'] ?? contact['name'])) {
        return;
      }
      final result = await run('renameContact', {'device': id, 'name': name});
      if (result != null && mounted) {
        info(result['queued'] == true ? '等待对方上线后修改名称' : '对方设备名称已更新');
      }
    } else if (action == 'remove') {
      if (!await confirm(
            '删除好友「${_chatName(id)}」？',
            '将解除配对并删除双方这段会话的消息和聊天附件。对方离线时，重连后自动清理。其他会话和已另存的文件会保留。此操作无法撤销。',
          ) ||
          !mounted) {
        return;
      }
      final result = await run('removeContact', {'device': id});
      if (result == null || !mounted) return;
      _chatDrafts.remove(id)?.input.dispose();
      if (here.device == id) go('chat');
      info('已删除好友，将自动同步到对方设备');
    }
  }

  Future<void> _chatOptions(String id) async {
    final local = id == me['id'];
    final action = await popup<String>(
      _chatName(id),
      watchDevices: true,
      (ctx, _) => Column(
        children: [
          if (local)
            tile(I.lockKeyhole, '仅保存在本机', '这里的消息和附件不会自动发送给其他设备。', null)
          else ...[
            tile(I.fingerprint, '设备指纹', shortId(id), null),
            if (device(id) case final peer?) ..._accessOptions(peer, id),
            ..._contactActions(ctx, id),
          ],
          if (state['chatRoot'] is String)
            tile(
              I.folderOpen,
              '复制聊天目录',
              '复制本机存储路径',
              () => Navigator.pop(ctx, 'path'),
            ),
        ],
      ),
    );
    if (!mounted) return;
    if (action == 'remove' || action == 'rename') {
      await _editContact(id, action);
    }
    if (action == 'path') {
      await Clipboard.setData(ClipboardData(text: state['chatRoot']));
      if (mounted) info('已复制聊天目录');
    }
  }
}

Widget _savedEmpty(bool canDrop) {
  return Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(23),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (paperMode)
            Icon(I.bookmark, size: 52, color: ink)
          else
            ExcludeSemantics(
              child: SizedBox(
                width: 178,
                height: 126,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Container(
                      width: 114,
                      height: 114,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: adaptive(0xffe5efff, 0xff162b48),
                      ),
                    ),
                    Positioned(
                      left: 34,
                      top: 26,
                      child: Transform.rotate(
                        angle: -.20,
                        child: Container(
                          width: 62,
                          height: 74,
                          decoration: box(
                            color: adaptive(0xffa1c7ff, 0xff345a8a),
                            border: false,
                            r: 13,
                          ),
                        ),
                      ),
                    ),
                    Transform.rotate(
                      angle: .12,
                      child: Container(
                        width: 66,
                        height: 83,
                        decoration: box(color: sheetTone, r: 13).copyWith(
                          boxShadow: const [
                            BoxShadow(
                              color: Color(0x142255aa),
                              blurRadius: 12,
                              offset: Offset(1, 6),
                            ),
                          ],
                        ),
                        padding: const EdgeInsets.fromLTRB(12, 14, 12, 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(I.bookmark, size: 22, color: blue),
                            gap,
                            for (final width in [39.0, 29.0])
                              Container(
                                width: width,
                                height: 4,
                                margin: const EdgeInsets.only(bottom: 6),
                                decoration: box(
                                  color: adaptive(0xffb9d3fc, 0xff50729e),
                                  border: false,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    Positioned(
                      bottom: 13,
                      right: 24,
                      child: Container(
                        width: 42,
                        height: 42,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: actionFill,
                          border: Border.all(color: canvasTone, width: 3),
                        ),
                        child: const Icon(I.check, color: onAccent, size: 21),
                      ),
                    ),
                    Positioned(
                      left: 14,
                      bottom: 28,
                      child: Icon(I.sparkle, size: 16, color: blue),
                    ),
                    Positioned(
                      right: 20,
                      top: 12,
                      child: Icon(I.sparkles, size: 20, color: blue),
                    ),
                  ],
                ),
              ),
            ),
          space,
          txt('随手保存', size: 19, bold: true),
          gap,
          Text(
            canDrop ? '在下方写点什么，或把文件拖到这里' : '在下方记录文字，或点回形针保存文件',
            textAlign: TextAlign.center,
            style: style(14, sub),
          ),
        ],
      ),
    ),
  );
}
