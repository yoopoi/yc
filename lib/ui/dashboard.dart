part of '../main.dart';

extension _Dashboard on _Workspace {
  String _suffix(J d) {
    if (!devices.any(
      (other) => other['id'] != d['id'] && other['name'] == d['name'],
    )) {
      return '';
    }
    final id = d['id'] as String;
    return ' · ${(id.length > 6 ? id.substring(0, 6) : id).toUpperCase()}';
  }

  Widget _deviceSummary(J d, {bool detail = false}) {
    final J stats = d['stats'] ?? {};
    final num? total = stats['total'], free = stats['free'];
    final hasDisk =
        d['online'] == true && total != null && total > 0 && free != null;
    final phone = d['platform'] == 'Android';
    final fg = paperMode ? ink : onAccent;
    return LayoutBuilder(
      builder: (context, boxSize) {
        final large = boxSize.maxWidth >= 455;
        final margin = large ? 24.0 : 18.0;
        final inset = (boxSize.maxWidth * .37).clamp(
          76.0,
          large ? 194.0 : 154.0,
        );
        return Container(
          clipBehavior: Clip.antiAlias,
          constraints: BoxConstraints(minHeight: large ? 172 : 146),
          decoration: paperMode
              ? box(r: 16)
              : BoxDecoration(
                  borderRadius: BorderRadius.circular(16),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: darkMode
                        ? const [
                            Color(0xff123569),
                            Color(0xff184b98),
                            Color(0xff2069bf),
                          ]
                        : const [
                            Color(0xff1554cb),
                            Color(0xff216ee4),
                            Color(0xff479eff),
                          ],
                  ),
                ),
          child: Stack(
            alignment: Alignment.centerLeft,
            children: [
              if (!paperMode)
                Positioned.fill(child: DeviceBackdrop(phone: phone))
              else
                Positioned(
                  right: 10,
                  child: DeviceArt(phone: phone, width: inset - 12),
                ),
              Positioned.fill(
                child: Align(
                  alignment: Alignment.topRight,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: detail
                        ? null
                        : Icon(I.chevronRight, color: fg, size: 18),
                  ),
                ),
              ),
              Hit(
                Container(
                  alignment: Alignment.centerLeft,
                  constraints: BoxConstraints(minHeight: large ? 172 : 146),
                  padding: EdgeInsets.fromLTRB(margin, 16, inset, 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          if (d['self'] == true)
                            Icon(
                              phone ? I.smartphone : I.monitor,
                              color: fg,
                              size: 15,
                            )
                          else
                            DecoratedBox(
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: fg,
                              ),
                              child: Padding(
                                padding: const EdgeInsets.all(2),
                                child: statusDot(d['online'] == true),
                              ),
                            ),
                          const SizedBox(width: 7),
                          Expanded(
                            child: txt(
                              '${label(d)}  ·  ${d["platform"]}${_suffix(d)}',
                              c: fg,
                              size: 13,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 7),
                      LayoutBuilder(
                        builder: (context, constraints) => FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: constraints.maxWidth * 1.18,
                            ),
                            child: txt(
                              d['name'],
                              bold: true,
                              size: large ? 25 : 21,
                              c: fg,
                              lines: detail ? 2 : 1,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      if (detail && d['host'] != null && d['online'] == true)
                        txt(
                          d['via'] != null ? '中继连接' : d['host'],
                          c: fg,
                          size: 13,
                          lines: 2,
                        )
                      else if (hasDisk) ...[
                        Semantics(
                          label: '已用空间',
                          value:
                              '${((1 - free / total) * 100).clamp(0, 100).round()}%',
                          child: Container(
                            height: 6,
                            alignment: Alignment.centerLeft,
                            constraints: const BoxConstraints(maxWidth: 310),
                            decoration: box(
                              color: paperMode ? edge : const Color(0x55ffffff),
                              r: 6,
                              border: paperMode,
                            ),
                            child: FractionallySizedBox(
                              widthFactor: (1 - free / total)
                                  .clamp(0, 1)
                                  .toDouble(),
                              child: DecoratedBox(
                                decoration: box(r: 6, color: fg, border: false),
                                child: const SizedBox.expand(),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 7),
                        txt(
                          '${bytes(free)} 可用，共 ${bytes(total)}',
                          c: fg,
                          size: 12,
                          lines: 2,
                        ),
                      ] else
                        txt(detail ? label(d) : '查看设备详情', size: 13, c: fg),
                    ],
                  ),
                ),
                detail ? null : () => go('detail', id: d['id']),
                hover: const Color(0x0affffff),
                radius: 16,
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _shortcuts(bool desktop) {
    final List<(QuickGlyph, String, VoidCallback)> links = [
      (QuickGlyph.folder, '共享目录', () => go('files')),
      (QuickGlyph.send, '发送文件', quickSend),
      (QuickGlyph.clipboard, '剪贴板', () => clipboard('')),
      (QuickGlyph.network, '连接方式', () => go('network')),
    ];
    Widget item(int index) {
      final (glyph, title, action) = links[index];
      final art = ShortcutArt(glyph, size: desktop ? 39 : 37);
      final name = txt(title, bold: desktop, size: desktop ? 14 : 13, lines: 2);
      return Expanded(
        child: DecoratedBox(
          decoration: desktop
              ? box(r: 13, color: sheetTone)
              : const BoxDecoration(),
          child: Hit(
            Padding(
              padding: EdgeInsets.symmetric(
                horizontal: desktop ? 14 : 2,
                vertical: desktop ? 19 : 12,
              ),
              child: desktop
                  ? Row(
                      children: [
                        art,
                        gap,
                        Expanded(child: name),
                        Icon(I.chevronRight, color: sub, size: 14),
                      ],
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [art, const SizedBox(height: 7), name],
                    ),
            ),
            action,
            radius: 13,
          ),
        ),
      );
    }

    if (desktop) {
      return Column(
        children: [
          Row(children: [item(0), gap, item(1)]),
          gap,
          Row(children: [item(2), gap, item(3)]),
        ],
      );
    }
    return DecoratedBox(
      decoration: box(color: sheetTone, r: 14),
      child: Row(children: [for (int i = 0; i < 4; i++) item(i)]),
    );
  }

  Widget _peer(J peer, {required bool horizontal}) {
    final id = peer['id'] as String;
    final paired = peer['paired'] == true, live = peer['online'] == true;
    final status = paired ? label(peer) : '待配对';
    final canBrowse = paired && live;
    final phone = peer['platform'] == 'Android';
    Widget link(
      IconData icon,
      String title,
      VoidCallback? action, {
      int flex = 1,
    }) => Expanded(
      flex: flex,
      child: Hit(
        Container(
          constraints: BoxConstraints(minHeight: wide ? 40 : 48),
          alignment: Alignment.center,
          child: LayoutBuilder(
            builder: (ctx, bounds) {
              final color = action == null ? sub : blue;
              final showIcon =
                  bounds.maxWidth >=
                  28 + title.length * MediaQuery.textScalerOf(ctx).scale(13);
              return Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (showIcon) ...[
                    Icon(icon, size: 16, color: color),
                    const SizedBox(width: 7),
                  ],
                  Flexible(
                    child: txt(title, c: color, bold: true, size: 13, lines: 2),
                  ),
                ],
              );
            },
          ),
        ),
        action,
      ),
    );
    final identity = Hit(
      Padding(
        padding: const EdgeInsets.fromLTRB(10, 12, 14, 12),
        child: Row(
          children: [
            DeviceArt(phone: phone, width: 68),
            gap,
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  txt(peer['name'], bold: true, size: 16),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      statusDot(live),
                      tiny,
                      Flexible(
                        child: txt(
                          status,
                          size: 12,
                          c: live ? adaptive(0xff097653, 0xff72e3ba) : sub,
                        ),
                      ),
                      Flexible(
                        flex: 2,
                        child: txt(
                          '  ·  ${peer['platform']}${_suffix(peer)}',
                          size: 12,
                          c: sub,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (horizontal && canBrowse && peer['stats']?['free'] != null) ...[
              gap,
              Icon(I.hardDrive, color: sub, size: 15),
              tiny,
              Flexible(
                child: txt(
                  '${bytes(peer['stats']['free'])} 可用',
                  size: 13,
                  c: sub,
                ),
              ),
            ],
            tiny,
            Icon(I.chevronRight, color: sub, size: 17),
          ],
        ),
      ),
      () => go('detail', id: id),
      hint: '查看设备详情',
      radius: 14,
    );
    final actions = Row(
      children: [
        if (canBrowse) ...[
          link(I.folderOpen, '浏览文件', () => go('files', id: id), flex: 5),
          ColoredBox(color: edge, child: const SizedBox(width: 1, height: 16)),
          link(
            I.clipboardPaste,
            _pullingClipboard == id ? '正在获取…' : '获取剪贴板',
            _pullingClipboard == null ? () => _pullClipboard(id) : null,
            flex: 6,
          ),
          ColoredBox(color: edge, child: const SizedBox(width: 1, height: 16)),
        ],
        if (paired)
          link(I.messagesSquare, '聊天', () => go('chat', id: id), flex: 4)
        else
          link(I.link, '配对此设备', () => pair(peer)),
      ],
    );
    return DecoratedBox(
      decoration: box(r: 14, color: sheetTone),
      child: horizontal
          ? Row(
              children: [
                Expanded(child: identity),
                SizedBox(width: canBrowse ? 328 : 140, child: actions),
                gap,
              ],
            )
          : Column(
              children: [
                identity,
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: line,
                ),
                actions,
              ],
            ),
    );
  }

  Widget _prompt(
    IconData icon,
    String title,
    String body,
    VoidCallback? action, {
    String? callout,
  }) {
    return DecoratedBox(
      decoration: box(color: sheetTone, r: 14),
      child: Hit(
        Padding(
          padding: EdgeInsets.symmetric(
            horizontal: wide ? 20 : 14,
            vertical: wide ? 19 : 16,
          ),
          child: Row(
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: box(color: pale, border: paperMode, r: 14),
                child: Icon(icon, color: paperMode ? ink : blue, size: 24),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    txt(title, bold: true, size: 14, lines: 2),
                    tiny,
                    txt(body, c: sub, size: 12, lines: 4),
                  ],
                ),
              ),
              if (action != null) ...[
                gap,
                if (callout != null)
                  txt(callout, size: 13, c: blue, bold: true),
                Icon(
                  I.chevronRight,
                  color: callout == null ? sub : blue,
                  size: 16,
                ),
              ],
            ],
          ),
        ),
        action,
        radius: 14,
      ),
    );
  }

  Widget _inProgress() {
    final current = tasks
        .where((t) => _isMoving(t) || t['state'] == 'reconnecting')
        .toList();
    if (current.isEmpty) return const SizedBox.shrink();
    final waiting = current.where(_awaitingPeer).length;
    final moving = current.where(_isMoving).length;
    final reconnecting = current.length - moving - waiting;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: DecoratedBox(
        decoration: box(color: paperMode ? white : pale, border: paperMode),
        child: tile(
          I.arrowDownUp,
          [
            if (moving > 0) '$moving 项正在传输',
            if (waiting > 0) '$waiting 项等待上线',
            if (reconnecting > 0) '$reconnecting 项等待重连',
          ].join(' · '),
          current.length == 1
              ? _TransferStats(current).progress
              : '查看每台设备的传输进度',
          () => go('tasks'),
        ),
      ),
    );
  }

  Widget home() {
    final peers = remoteDevices
        .where(
          (d) => '${d['name']} ${d['platform']} ${d['id']}'
              .toLowerCase()
              .contains(query),
        )
        .toList();
    final connected = peers
        .where((d) => d['online'] == true && d['paired'] == true)
        .length;
    final pending = peers.where((d) => d['paired'] == false).length;
    final counts = [
      if (connected > 0 || pending == 0) '$connected 台已连接',
      if (pending > 0) '$pending 台待配对',
    ].join(' · ');
    final docs = recent
        .where((f) => f['name'].toString().toLowerCase().contains(query))
        .take(5)
        .toList();
    final warning = state['warning'] as String?;
    return ListView(
      key: const PageStorageKey('home'),
      padding: const EdgeInsets.only(bottom: 30),
      children: [
        if (query.isEmpty) ...[
          if (_sharedFiles.isNotEmpty && !_handlingShared) ...[
            _prompt(
              I.send,
              '${_sharedFiles.length} 个分享文件待发送',
              '选择接收设备，或取消这次分享。',
              () => _sendSharedFiles(retry: true),
              callout: '继续',
            ),
            gap,
          ],
          LayoutBuilder(
            builder: (c, b) {
              if (b.maxWidth >= 795 &&
                  MediaQuery.textScalerOf(c).scale(14) <= 17) {
                return Row(
                  children: [
                    Expanded(flex: 53, child: _deviceSummary(me)),
                    const SizedBox(width: 14),
                    Expanded(flex: 47, child: _shortcuts(true)),
                  ],
                );
              }
              return Column(
                children: [
                  _deviceSummary(me),
                  const SizedBox(height: 12),
                  _shortcuts(false),
                ],
              );
            },
          ),
          _inProgress(),
          if (_conflictCount > 0) ...[
            gap,
            _prompt(
              I.fileWarning,
              '$_conflictCount 个同步冲突待处理',
              '请确认两端需要保留的版本。',
              () => go('folderSync'),
              callout: '处理冲突',
            ),
          ],
        ],
        SizedBox(height: wide ? 20 : 8),
        Row(
          children: [
            txt('其他设备', size: 17, bold: true),
            gap,
            if (peers.isNotEmpty)
              Expanded(child: txt(counts, size: 12, c: sub, lines: 2))
            else
              const Spacer(),
            iconBtn(I.refreshCw, '刷新设备', refresh, small: wide),
          ],
        ),
        if (wide) const SizedBox(height: 6),
        if (warning != null && query.isEmpty) ...[
          _prompt(I.unplug, '检查连接', warning, () => go('network')),
          if (peers.isNotEmpty) gap,
        ],
        if (peers.isEmpty && query.isNotEmpty)
          _prompt(I.search, '没有匹配的设备', '试试设备名称或系统类型', null)
        else if (peers.isEmpty && warning == null)
          _prompt(
            I.radar,
            '发现附近设备',
            '在另一台设备上打开 硬传，或输入 IP 地址连接。',
            addDevice,
          )
        else if (peers.isNotEmpty)
          LayoutBuilder(
            builder: (c, b) {
              final n = peers.length == 1
                  ? 1
                  : b.maxWidth >= 1060 && peers.length >= 3
                  ? 3
                  : b.maxWidth >= 656
                  ? 2
                  : 1;
              final width = (b.maxWidth - 12 * (n - 1)) / n;
              return Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  for (final peer in peers)
                    SizedBox(
                      key: ValueKey(peer['id']),
                      width: width,
                      child: _peer(peer, horizontal: width >= 740),
                    ),
                ],
              );
            },
          ),
        SizedBox(height: wide ? 14 : 8),
        section(
          '最近查看',
          action: Hit(
            Container(
              height: 48,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Row(
                children: [
                  txt('全部', c: blue, size: 13),
                  tiny,
                  Icon(I.chevronRight, color: blue, size: 14),
                ],
              ),
            ),
            () => go('recent'),
          ),
        ),
        if (docs.isEmpty)
          query.isEmpty
              ? _prompt(
                  I.history,
                  '还没有查看记录',
                  '打开过的文件会显示在这里',
                  () => importFiles(''),
                  callout: '导入文件',
                )
              : _prompt(I.search, '没有匹配的文件', '试试其他关键词', null)
        else
          panel([
            for (final f in docs)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: recentRow(f),
              ),
          ]),
      ],
    );
  }
}
