part of '../main.dart';

typedef _PopupBuilder = Widget Function(BuildContext, StateSetter);

extension _Dialogs on _Workspace {
  String shortId(String key) => RegExp(
    r'.{1,4}',
  ).allMatches(key).take(3).map((match) => match[0]!.toUpperCase()).join('  ');

  Future<T?> popup<T>(
    String title,
    _PopupBuilder builder, {
    _PopupBuilder? footer,
    bool watchDevices = false,
  }) {
    // Dialogs have their own route. Reuse the workspace's current snapshot
    // instead of starting another discovery or network polling loop.
    final snapshots = watchDevices
        ? Stream.periodic(
            Duration(milliseconds: reduceMotion ? 2200 : 850),
            (_) => state,
          ).distinct()
        : null;
    return showCupertinoDialog<T>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => SafeArea(
        child: AnimatedPadding(
          duration: reduceMotion
              ? Duration.zero
              : const Duration(milliseconds: 150),
          padding:
              MediaQuery.viewInsetsOf(ctx) +
              const EdgeInsets.fromLTRB(12, kIsWeb ? 44 : 12, 12, 12),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 448, maxHeight: 660),
              child: StreamBuilder<J>(
                stream: snapshots,
                builder: (_, _) => StatefulBuilder(
                  builder: (ctx, update) => LayoutBuilder(
                    builder: (_, bounds) {
                      final compact = bounds.maxHeight < 210;
                      final content = Padding(
                        padding: const EdgeInsets.all(12),
                        child: builder(ctx, update),
                      );
                      final actions = footer?.call(ctx, update);
                      final panel = Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(18, 4, 5, 4),
                            child: Row(
                              children: [
                                Expanded(
                                  child: txt(title, size: 17, bold: true),
                                ),
                                iconBtn(I.x, '关闭', () => Navigator.pop(ctx)),
                              ],
                            ),
                          ),
                          line,
                          if (compact)
                            content
                          else
                            Flexible(
                              child: SingleChildScrollView(child: content),
                            ),
                          if (actions != null) ...[
                            line,
                            ColoredBox(
                              color: canvasTone,
                              child: Padding(
                                padding: const EdgeInsets.all(12),
                                child: actions,
                              ),
                            ),
                          ],
                        ],
                      );
                      return Container(
                        decoration: box(color: sheetTone, r: 16),
                        clipBehavior: Clip.antiAlias,
                        child: DefaultTextStyle(
                          style: style().copyWith(
                            fontFamily: kIsWeb ? 'SyncUI' : null,
                          ),
                          child: compact
                              ? SingleChildScrollView(child: panel)
                              : panel,
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _primary(IconData icon, String title, VoidCallback? action) {
    final enabled = action != null;
    final fg = enabled
        ? onAccent
        : paperMode
        ? ink
        : sub;
    return DecoratedBox(
      decoration: box(
        color: enabled ? (paperMode ? ink : actionFill) : sheetTone,
        border: !enabled,
        r: 10,
      ),
      child: Hit(
        Container(
          constraints: const BoxConstraints(minHeight: 48),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 18, color: fg),
              gap,
              Flexible(child: txt(title, c: fg, bold: true)),
            ],
          ),
        ),
        action,
        hover: !enabled
            ? sheetTone
            : paperMode
            ? ink
            : adaptive(0xff145ed0, 0xff1b58be),
      ),
    );
  }

  Future<bool> confirm(String title, String tip) async =>
      await popup<bool>(
        title,
        (_, _) => Padding(
          padding: const EdgeInsets.all(8),
          child: Text(tip, style: style(14, sub)),
        ),
        footer: (ctx, _) => Row(
          children: [
            Expanded(child: button(I.x, '取消', () => Navigator.pop(ctx, false))),
            gap,
            Expanded(
              child: _primary(I.check, '确认', () => Navigator.pop(ctx, true)),
            ),
          ],
        ),
      ) ??
      false;

  Future<String?> input(
    String title,
    String hint, {
    String initial = '',
    String? note,
    bool numeric = false,
    String? fingerprint,
  }) {
    var text = initial;
    bool valid() => numeric ? text.length == 8 : text.trim().isNotEmpty;
    void submit(BuildContext ctx) {
      if (valid()) Navigator.pop(ctx, text.trim());
    }

    TextEditingController? controller;
    return popup<String>(
      title,
      (ctx, update) {
        if (controller == null) {
          final edit = TextEditingController(text: initial);
          controller = edit;
          ModalRoute.of(ctx)!.completed.then((_) => edit.dispose());
        }
        return Padding(
          padding: const EdgeInsets.all(5),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (fingerprint != null) ...[_fingerprint(fingerprint), gap],
              CupertinoTextField(
                placeholder: hint,
                placeholderStyle: style(14, sub),
                decoration: box(color: canvasTone, r: 9),
                keyboardAppearance: darkMode
                    ? Brightness.dark
                    : Brightness.light,
                cursorColor: blue,
                autofocus: true,
                controller: controller,
                padding: const EdgeInsets.all(14),
                maxLength: numeric ? 8 : 180,
                autocorrect: false,
                enableSuggestions: false,
                textInputAction: TextInputAction.done,
                keyboardType: numeric
                    ? TextInputType.number
                    : TextInputType.text,
                inputFormatters: numeric
                    ? [FilteringTextInputFormatter.digitsOnly]
                    : null,
                style: numeric
                    ? style(18, ink, FontWeight.w600).copyWith(letterSpacing: 2)
                    : style(16),
                onChanged: (v) => update(() => text = v),
                onSubmitted: (v) {
                  text = v;
                  submit(ctx);
                },
              ),
              if (numeric) ...[
                tiny,
                Align(
                  alignment: Alignment.centerRight,
                  child: txt('已输入 ${text.length} / 8 位', c: sub, size: 12),
                ),
              ],
              if (note != null) ...[gap, Text(note, style: style(13, sub))],
            ],
          ),
        );
      },
      footer: (ctx, _) =>
          _primary(I.check, '确定', valid() ? () => submit(ctx) : null),
    );
  }

  Widget _fingerprint(String id) => Container(
    decoration: box(color: canvasTone, r: 10),
    padding: const EdgeInsets.all(12),
    child: Row(
      children: [
        Icon(I.fingerprint, size: 23, color: paperMode ? ink : blue),
        gap,
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              txt('设备指纹', size: 12, c: sub),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: txt(shortId(id), bold: true, size: 15),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  Future<void> _pairByCode(J peer, {String? error}) async {
    final value = await input(
      '与 ${peer['name']} 配对',
      '输入对方的 8 位配对码',
      numeric: true,
      fingerprint: peer['id'],
      note: [
        ?error,
        '请在对方的「添加设备」中生成配对码，核对设备指纹后输入。配对后双方可读取彼此的共享目录，在线时可获取对方的系统剪贴板。',
      ].join('\n'),
    );
    if (value != null &&
        await run('pair', {'device': peer['id'], 'pin': value}, '设备已配对') !=
            null) {
      go('detail', id: peer['id']);
    }
  }

  Future<void> manual() async {
    final ip = await input(
      '通过 IP 地址连接',
      '例如 192.168.1.20',
      note: '输入另一端「连接方式」中显示的 IPv4 地址。跨网络时需已有可互通的 VPN 或路由。',
    );
    if (ip == null) return;
    final result = await run('probe', {'ip': ip});
    if (result == null) return;
    final p = device(result['device']);
    if (p != null && p['paired'] != true) {
      await pair(p);
    } else {
      go('detail', id: result['device']);
    }
  }

  Widget _peerChoice(J peer, VoidCallback? action, {bool? selected}) {
    final singleChoice = selected == null;
    final pending = peer['paired'] != true;
    final live = peer['online'] == true;
    final self = peer['self'] == true;
    final status = self
        ? '仅保存在本机'
        : pending
        ? '待配对'
        : !live
        ? '离线'
        : singleChoice
        ? '已连接'
        : '在线';
    final active = selected == true;
    final color = paperMode
        ? ink
        : action == null
        ? sub
        : blue;
    final details = self
        ? ''
        : [
            peer['platform'],
            peer['via'] != null ? label(peer) : peer['host'],
          ].whereType<String>().where((s) => s.isNotEmpty).join(' · ');
    return Semantics(
      checked: selected,
      child: Container(
        key: ValueKey(peer['id']),
        margin: const EdgeInsets.only(bottom: 6),
        decoration: box(color: active ? pale : sheetTone, r: 11).copyWith(
          border: Border.all(
            color: active
                ? color
                : paperMode
                ? ink
                : edge,
            width: active && paperMode ? 2 : 1,
          ),
        ),
        child: Hit(
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Icon(
                  self
                      ? I.bookmark
                      : isDesktopPlatform(peer['platform'])
                      ? I.monitor
                      : I.smartphone,
                  size: 23,
                  color: color,
                ),
                gap,
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      txt(
                        peer['name'],
                        bold: true,
                        c: action == null ? sub : ink,
                      ),
                      tiny,
                      Row(
                        children: [
                          if (!pending && !self) ...[statusDot(live), tiny],
                          txt(
                            status,
                            c: pending
                                ? blue
                                : live
                                ? adaptive(0xff147657, 0xff72e3ba)
                                : sub,
                            size: 12,
                          ),
                          if (details.isNotEmpty)
                            Expanded(
                              child: txt('  ·  $details', c: sub, size: 12),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
                gap,
                if (singleChoice)
                  Icon(I.chevronRight, color: sub, size: 17)
                else if (action == null)
                  Icon(I.unplug, color: paperMode ? ink : sub, size: 18)
                else
                  Container(
                    width: 22,
                    height: 22,
                    decoration: box(
                      color: active
                          ? (paperMode ? ink : actionFill)
                          : sheetTone,
                      r: 6,
                      border: !active,
                    ),
                    child: active
                        ? const Icon(I.check, color: onAccent, size: 16)
                        : null,
                  ),
              ],
            ),
          ),
          action,
          hover: action == null
              ? sheetTone
              : active
              ? pale
              : mist,
        ),
      ),
    );
  }

  Future<void> addDevice() async {
    var refreshing = false;
    final value = await popup<String>(
      '添加设备',
      (ctx, update) {
        // Let the device chooser yield to a live request without stacking
        // routes. PIN entry and other dialogs keep their user's focus.
        _handoffDeviceList = () {
          if (ctx.mounted && ModalRoute.of(ctx)?.isCurrent == true) {
            Navigator.pop(ctx, 'incoming');
          }
        };
        final others = remoteDevices;
        final peers = [
          for (final d in others)
            if (d['paired'] != true) d,
          for (final d in others)
            if (d['paired'] == true && d['online'] == true) d,
        ];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: txt('附近设备 · ${peers.length}', bold: true, size: 15),
                ),
                Hit(
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 12,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          I.refreshCw,
                          color: paperMode ? ink : blue,
                          size: 15,
                        ),
                        tiny,
                        txt(refreshing ? '刷新中' : '刷新', size: 13, c: blue),
                      ],
                    ),
                  ),
                  refreshing
                      ? null
                      : () async {
                          update(() => refreshing = true);
                          await run('refresh');
                          if (ctx.mounted) update(() => refreshing = false);
                        },
                ),
              ],
            ),
            if (peers.isEmpty)
              Container(
                decoration: box(color: canvasTone),
                padding: const EdgeInsets.all(16),
                child: Column(
                  children: [
                    Icon(I.radar, size: 28, color: paperMode ? ink : blue),
                    gap,
                    txt('正在发现设备', bold: true),
                    tiny,
                    Text(
                      state['warning'] ?? '请让两台设备连接同一网络，并保持应用打开。',
                      textAlign: TextAlign.center,
                      style: style(13, sub),
                    ),
                  ],
                ),
              )
            else
              for (final d in peers)
                _peerChoice(d, () => Navigator.pop(ctx, d['id'])),
            space,
            txt('其他连接方式', bold: true, size: 15),
            tiny,
            tile(
              I.network,
              '输入 IP 地址',
              '手动连接局域网或 VPN 中的设备',
              () => Navigator.pop(ctx, 'ip'),
            ),
            if (!kIsWeb && me['platform'] == 'Android')
              tile(
                I.smartphone,
                '手机直连',
                '蓝牙发现并协商临时 Wi-Fi',
                () => Navigator.pop(ctx, 'nearby'),
              ),
            tile(
              I.cable,
              '连接方式',
              'USB 有线、蓝牙、中继与网卡',
              () => Navigator.pop(ctx, 'network'),
            ),
          ],
        );
      },
      watchDevices: true,
      footer: (ctx, _) =>
          _primary(I.keyRound, '生成本机配对码', () => Navigator.pop(ctx, 'pin')),
    );
    _handoffDeviceList = null;
    if (value == 'incoming') {
      final incoming = _pendingPair();
      if (mounted && incoming != null) await pair(incoming);
    } else if (value == 'pin') {
      await _showPin();
    } else if (value == 'nearby') {
      await nearby();
    } else if (value == 'ip') {
      await manual();
    } else if (value == 'network') {
      go('network');
    } else if (value != null) {
      final peer = device(value);
      if (peer == null) {
        info('设备已离线，请重新搜索');
      } else if (peer['paired'] == true) {
        go('detail', id: value);
      } else {
        await pair(peer);
      }
    }
  }

  Future<void> _showPin() async {
    final result = await run('pin');
    if (result == null) return;
    final pin = result['pin'] as String;
    final until =
        state['pinUntil'] as int? ??
        DateTime.now().millisecondsSinceEpoch + 120000;
    final ticks = Stream.periodic(const Duration(seconds: 1), (i) => i);
    try {
      await popup<void>(
        '本机配对码',
        (ctx, _) => Padding(
          padding: const EdgeInsets.all(6),
          child: Column(
            children: [
              txt(me['name'], bold: true, size: 16),
              if ((me['host'] ?? '') != '')
                txt(me['host'], c: sub, lines: 3, size: 13),
              space,
              StreamBuilder<int>(
                stream: ticks,
                builder: (_, _) {
                  final left =
                      ((until - DateTime.now().millisecondsSinceEpoch) / 1000)
                          .ceil();
                  final valid = left > 0 && pin == state['pin'];
                  return Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(16),
                    decoration: box(color: paperMode ? sheetTone : pale),
                    child: Column(
                      children: [
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          child: txt(
                            valid
                                ? '${pin.substring(0, 4)}  ${pin.substring(4)}'
                                : '已使用或已失效',
                            c: valid ? blue : sub,
                            bold: true,
                            size: valid ? 34 : 20,
                          ),
                        ),
                        if (valid) ...[
                          tiny,
                          txt('$left 秒后失效', c: sub, size: 13),
                        ],
                      ],
                    ),
                  );
                },
              ),
              gap,
              _fingerprint(me['id']),
              gap,
              Text(
                '仅在信任的设备上输入，配对后可互相读取共享目录和系统剪贴板。关闭此窗口后配对码立即作废。',
                style: style(13, sub),
              ),
            ],
          ),
        ),
        footer: (ctx, _) => _primary(I.check, '完成', () => Navigator.pop(ctx)),
      );
    } finally {
      await run('endPin');
    }
  }

  Future<void> quickSend([String? target]) async {
    if (pairedDevices.isEmpty) {
      await addDevice();
      return;
    }
    if (desktopFiles) {
      // A tab can hold a draft for a different recipient, even at the root.
      _rememberFiles();
      final root = (page: 'files', device: me['id'] as String, path: '');
      final idle = _book.opened.where(
        (tab) =>
            tab.place == root &&
            !tab.selecting &&
            tab.marks.isEmpty &&
            tab.filter.isEmpty &&
            tab.recipient == null,
      );
      _showTab(idle.firstOrNull ?? _book.create(root));
    } else {
      go('files');
    }
    updateUI(() {
      selecting = true;
      preferred = target;
    });
    info('选择文件或文件夹后，点击「发送」');
  }

  Widget _sendSummary(List<J> items) {
    final folders = items.where((d) => d['dir'] == true).length;
    final size = items.fold<int>(0, (n, d) => n + (d['size'] as int? ?? 0));
    return Container(
      decoration: box(color: canvasTone, r: 10),
      padding: const EdgeInsets.all(12),
      child: Row(
        children: [
          Icon(
            folders > 0 ? I.folder : I.file,
            color: paperMode ? ink : blue,
            size: 22,
          ),
          gap,
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                txt(
                  items.length == 1
                      ? items.first['name']
                      : '已选择 ${items.length} 项',
                  bold: true,
                ),
                tiny,
                txt(
                  folders == 0
                      ? bytes(size)
                      : '${items.length - folders} 个文件 · $folders 个文件夹',
                  c: sub,
                  size: 12,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<({String? action, Set<String> ids, bool deselected})> _pickRecipients(
    List<J> items, {
    String? target,
    bool shared = false,
    bool forwarding = false,
    required bool allowOffline,
  }) async {
    Set<String> available(List<J> options) => {
      for (final d in options)
        if (allowOffline || d['online'] == true) d['id'] as String,
    };
    var deselectedTarget = false;
    final toChats = forwarding || shared && chatOnly;
    List<J> recipients() => [
      if (toChats)
        {
          'id': me['id'],
          'self': true,
          'name': '我的本地',
          'paired': true,
          'online': true,
        },
      ...pairedDevices,
    ];
    final initial = available(recipients());
    final ids = <String>{
      if (target != null && initial.contains(target)) target,
      // A different peer going offline must not silently choose a recipient.
      if (!toChats &&
          target == null &&
          initial.length == 1 &&
          pairedDevices.length == 1)
        initial.single,
    };
    var changed = target != null && !initial.contains(target);
    late Set<String> eligible;
    final picked = await popup<String>(
      forwarding
          ? '转发给'
          : toChats
          ? '选择会话'
          : '发送到设备',
      (ctx, update) {
        final options = recipients();
        final live = options.where((d) => d['online'] == true).length;
        eligible = available(options);
        if (!eligible.containsAll(ids)) {
          ids.retainAll(eligible);
          changed = true;
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (forwarding && items.length > 1)
              Container(
                decoration: box(color: canvasTone, r: 10),
                padding: const EdgeInsets.all(12),
                child: txt(_selectionSummary(items), bold: true, lines: 2),
              )
            else if (forwarding && items.first['kind'] == 'text')
              Container(
                decoration: box(color: canvasTone, r: 10),
                padding: const EdgeInsets.all(12),
                child: txt(items.first['text'], lines: 3),
              )
            else
              _sendSummary(items),
            if (shared && items.length > 1)
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 114),
                child: ListView.builder(
                  primary: false,
                  shrinkWrap: true,
                  itemCount: items.length,
                  itemBuilder: (_, index) => Padding(
                    padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
                    child: txt(items[index]['name'], size: 13, lines: 2),
                  ),
                ),
              ),
            if (eligible.isEmpty)
              empty(
                I.monitorSmartphone,
                options.isEmpty ? '还没有配对设备' : '暂无在线设备',
                shared
                    ? '先添加设备，配对期间会保留分享的文件。'
                    : options.isEmpty
                    ? '添加设备并完成配对，即可发送文件。'
                    : '请让接收设备保持联网并打开应用。',
              )
            else ...[
              gap,
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 7),
                child: txt(
                  toChats ? '保存或发送到' : '接收设备 · $live 台在线',
                  size: 14,
                  bold: true,
                ),
              ),
              if (allowOffline && live < options.length)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    '可选择离线设备。双方上线后自动发送，手机需在前台打开 硬传。',
                    style: style(13, sub),
                  ),
                ),
              if (changed)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text('已移除不可用的设备，请核对接收设备。', style: style(13, red)),
                ),
            ],
            for (final d in options)
              _peerChoice(
                d,
                !eligible.contains(d['id'])
                    ? null
                    : () => update(() {
                        changed = false;
                        if (!ids.add(d['id'])) ids.remove(d['id']);
                        if (d['id'] == target) {
                          deselectedTarget = !ids.contains(target);
                        }
                      }),
                selected: ids.contains(d['id']),
              ),
            if (toChats)
              tile(I.plus, '添加设备', null, () => Navigator.pop(ctx, 'add')),
          ],
        );
      },
      watchDevices: true,
      footer: (ctx, update) {
        if (eligible.isEmpty) {
          return _primary(I.plus, '添加设备', () => Navigator.pop(ctx, 'add'));
        }
        final all = ids.length == eligible.length;
        final overLimit = ids.length * items.length > 512;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: txt(
                    toChats
                        ? '已选 ${items.length} 项 · ${ids.length} 个会话'
                        : '已选 ${items.length} 项 · ${ids.length} 台设备',
                    c: sub,
                    size: 13,
                    lines: 2,
                  ),
                ),
                Hit(
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: 12,
                      horizontal: 8,
                    ),
                    child: txt(all ? '取消全选' : '全选', bold: true, c: blue),
                  ),
                  () => update(() {
                    changed = false;
                    if (all) {
                      ids.clear();
                    } else {
                      ids.addAll(eligible);
                    }
                    if (eligible.contains(target)) deselectedTarget = all;
                  }),
                ),
              ],
            ),
            _primary(
              I.send,
              overLimit
                  ? '任务超过 512 个，请分批发送'
                  : ids.isEmpty
                  ? (toChats ? '请选择会话' : '请选择接收设备')
                  : forwarding
                  ? '转发到 ${ids.length} 个会话'
                  : toChats
                  ? (ids.length == 1 && ids.contains(me['id'])
                        ? '保存到我的本地'
                        : '发送到 ${ids.length} 个会话')
                  : '发送给 ${ids.length} 台设备',
              ids.isEmpty || overLimit
                  ? null
                  : () {
                      if (!available(recipients()).containsAll(ids)) {
                        update(() => changed = true);
                        return;
                      }
                      Navigator.pop(ctx, 'send');
                    },
            ),
          ],
        );
      },
    );
    return (action: picked, ids: ids, deselected: deselectedTarget);
  }

  Future<void> sendItems(List<J> items) async {
    if (items.isEmpty) return;
    final origin = here;
    final share = (state['root'], state['shareId']);
    final tab = _inExplorer ? _book.current : null;
    bool atOrigin() =>
        here == origin &&
        (state['root'], state['shareId']) == share &&
        (_inExplorer ? _book.current : null) == tab;
    final paths = {for (final item in items) item['path'] as String};
    final fromSelection = selecting && setEquals(marked, paths);
    final target = fromSelection ? preferred : null;
    final choice = await _pickRecipients(
      items,
      target: target,
      allowOffline:
          local &&
          items.every(
            (item) => item['device'] == null || item['device'] == me['id'],
          ),
    );
    if (!mounted) return;
    if (!atOrigin()) {
      if (choice.action == 'send') info('文件位置已变化，请重新选择后发送');
      return;
    }
    if (choice.deselected && preferred == target) preferred = null;
    if (choice.action == 'add') {
      await addDevice();
    } else if (choice.action == 'send') {
      final recipient = preferred;
      final result = await run('sendMany', {
        'devices': choice.ids.toList(),
        'items': items,
      });
      if (!mounted || result == null) return;
      // Queuing can finish after the user has started a different draft.
      if (!atOrigin()) {
        if (fromSelection &&
            tab != null &&
            tab.place == origin &&
            tab.recipient == recipient &&
            setEquals(tab.marks, paths)) {
          tab.clearSelection();
        }
        return;
      }
      if (fromSelection) {
        if (preferred != recipient || !setEquals(marked, paths)) return;
        marked.clear();
        selecting = false;
        preferred = null;
      }
      go('tasks');
    }
  }

  Future<void> importFiles(String path, {bool paste = false}) async {
    final result = await run(paste ? 'paste' : 'import', {'path': path});
    if (result == null) return;
    if (result['count'] > 0) {
      info('已导入 ${result['count']} 个文件');
      if (page == 'files') {
        await load();
      } else {
        go('files', path: path);
      }
    } else if (paste) {
      info('系统剪贴板中没有可导入的文件');
    }
  }

  // The system clipboard is shared by both panes. Serialize user gestures so
  // a slower response can't overwrite a more recent selection.
  Future<void> _pullClipboard(String id) async {
    if (_isRight) return _host._pullClipboard(id);
    if (_pullingClipboard != null) {
      info('正在获取剪贴板，请稍候');
      return;
    }
    final source = device(id);
    if (source == null ||
        source['self'] == true ||
        source['paired'] != true ||
        source['online'] != true) {
      info('请先连接已配对的设备');
      return;
    }
    updateUI(() => _pullingClipboard = id);
    try {
      final result = await run('clipboardPull', {'device': id});
      if (result == null) return;
      final content = switch (result['kind']) {
        'text' => '文字',
        'image' => '图片',
        'files' => '${result['count']} 个文件',
        _ => null,
      };
      info(content == null ? '未获取到剪贴板内容，请检查两端版本' : '$content已复制到本机剪贴板，可直接粘贴');
    } finally {
      updateUI(() => _pullingClipboard = null);
    }
  }

  Future<void> clipboard(String folder) async {
    final destination = page == 'files' ? here.device : me['id'];
    final targetScope = _scopeOf(destination);
    final options = <J>[
      ?clip,
      for (final d in devices)
        if (d['online'] == true &&
            d['stats']?['clip'] != null &&
            d['id'] != clip?['device'])
          {
            ...d['stats']['clip'],
            'device': d['id'],
            'shareId': ?_scopeOf(d['id']),
          },
    ];
    final choice = await popup<int>(
      page == 'files'
          ? '粘贴到${folder.isEmpty ? '共享目录' : folder.split('/').last}'
          : '剪贴板',
      (ctx, _) {
        final sources = online.where((d) => d['paired'] == true);
        return Column(
          children: [
            if (sources.isNotEmpty) ...[
              section('获取设备剪贴板'),
              for (final d in sources)
                tile(
                  isMobilePlatform(d['platform']) ? I.smartphone : I.monitor,
                  '${d['name']}${_suffix(d)}',
                  isMobilePlatform(d['platform'])
                      ? '复制到本机剪贴板，对方需在前台打开 硬传'
                      : '复制到本机剪贴板',
                  () {
                    Navigator.pop(ctx);
                    _pullClipboard(d['id']);
                  },
                  end: txt('获取', c: blue, bold: true, size: 13),
                ),
              line,
              gap,
              section('粘贴文件'),
            ],
            if (destination == me['id'])
              tile(
                I.clipboardPaste,
                '从系统剪贴板导入',
                '导入在系统中复制的文件',
                () => Navigator.pop(ctx, -1),
              ),
            for (final (i, f) in options.indexed)
              tile(
                f['dir'] == true ? I.folder : I.file,
                f['name'],
                '${f['cut'] == true ? '移动自' : '来自'} ${device(f['device'])?['name'] ?? '其他设备'}',
                () => Navigator.pop(ctx, i),
              ),
            // The OS clipboard may contain files even when there is no
            // 硬传 copy/cut marker. Don't read it to populate this list.
            if (options.isEmpty && destination != me['id'])
              empty(I.clipboard, '没有共享的剪贴板文件', '在已连接设备的文件菜单中选择「复制」，即可在这里粘贴。'),
          ],
        );
      },
      watchDevices: true,
    );
    if (choice == null || !mounted) return;
    if (targetScope != _scopeOf(destination) ||
        (choice >= 0 &&
            options[choice]['shareId'] !=
                _scopeOf(options[choice]['device']))) {
      info('共享目录已更换，请重新复制文件');
      return;
    }
    if (choice == -1) {
      await importFiles(folder, paste: true);
      return;
    }
    final item = options[choice];
    if (item['cut'] == true) {
      if (item['device'] != destination) {
        info('剪切仅支持同一台设备，跨设备请使用复制或发送');
        return;
      }
      final result = await _copyWithConflicts('change', {
        ...item,
        'action': 'move',
        'newName': folder,
      });
      if (result != null && result['count'] != 0) {
        info('已移动');
        clip = null;
        if (mounted && page == 'files') _refreshFiles();
      }
      return;
    }
    await transfer(item, destination, folder);
  }
}
