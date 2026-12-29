part of '../main.dart';

extension _Devices on _Workspace {
  String label(J peer) => peer['self'] == true
      ? '本机'
      : peer['paired'] != true
      ? '待配对'
      : peer['online'] != true
      ? '离线'
      : peer['via'] != null
      ? '经 ${device(peer['via'])?['name'] ?? '中继'}'
      : peer['usbConnected'] == true
      ? 'USB 有线已连接'
      : '已连接';
  Widget panel(List<Widget> children) => Container(
    decoration: box(color: sheetTone),
    child: Column(children: children),
  );
  Widget empty(IconData icon, String title, String body, {Widget? action}) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 25, horizontal: 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 57,
              height: 57,
              decoration: box(color: mist, border: false, r: 19),
              child: Icon(
                icon,
                color: paperMode ? ink : adaptive(0xff758dae, 0xff91a7c7),
                size: 29,
              ),
            ),
            gap,
            txt(title, bold: true, size: 15),
            tiny,
            Text(body, textAlign: TextAlign.center, style: style(13, sub)),
            if (action != null) ...[space, action],
          ],
        ),
      );
  Widget metric(String title, String value, double? fraction, Color color) {
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          txt(title, c: sub, size: 12),
          tiny,
          txt(value, c: fraction == null ? sub : color, bold: true, size: 21),
          gap,
          bar(fraction ?? 0, color: color),
        ],
      ),
    );
  }

  Widget _detailActions(List<Widget> actions) => LayoutBuilder(
    builder: (context, bounds) {
      final minWidth = MediaQuery.textScalerOf(context).scale(13) * 5 + 58;
      final fitsAll = bounds.maxWidth >= (minWidth + 10) * actions.length - 10;
      final columns = fitsAll
          ? actions.length
          : bounds.maxWidth >= 2 * minWidth + 10
          ? 2
          : 1;
      final itemWidth = (bounds.maxWidth - (columns - 1) * 10) / columns;
      return Wrap(
        spacing: 10,
        runSpacing: 10,
        children: [
          for (int i = 0; i < actions.length; i++)
            SizedBox(
              width: wide && fitsAll
                  ? null
                  : (i == actions.length - 1 && columns == 2 && i.isEven
                        ? bounds.maxWidth
                        : itemWidth),
              child: actions[i],
            ),
        ],
      );
    },
  );
  Widget details() {
    final p = selected;
    final J s = p['stats'] ?? {};
    final key = p['id'];
    final bool paired = p['paired'] == true, online = p['online'] == true;
    final num? cpu = s['load'];
    double? ratio(String all, String unused) =>
        s[all] != null && s[all] > 0 && s[unused] != null
        ? (1 - s[unused] / s[all]).toDouble()
        : null;
    final ram = ratio('memory', 'available'), disk = ratio('total', 'free');
    String percent(num? n) => n == null ? '—' : '${(100 * n).round()}%';
    return ListView(
      key: ValueKey('detail$key'),
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        _deviceSummary(p, detail: true),
        space,
        if (online && paired) ...[
          _detailActions([
            button(
              I.folderOpen,
              '浏览文件',
              () => go('files', id: key),
              primary: true,
            ),
            if (!local) button(I.send, '发送文件', () => quickSend(key)),
            if (!local)
              button(
                I.clipboardPaste,
                _pullingClipboard == key ? '正在获取…' : '获取剪贴板',
                _pullingClipboard == null ? () => _pullClipboard(key) : null,
                color: _pullingClipboard == null ? blue : sub,
              ),
            if (!local)
              button(I.messagesSquare, '聊天', () => go('chat', id: key)),
            if (!local)
              button(I.folderSync, '文件夹同步', () => go('folderSync', id: key)),
            if (!kIsWeb &&
                !local &&
                p['platform'] == 'Windows' &&
                p['via'] == null &&
                p['reverse'] != true)
              button(I.terminal, '远程终端', () {
                if (s['terminalApproval'] != true) {
                  info('请将电脑端更新至支持远程终端的版本。');
                  return;
                }
                Navigator.push(
                  context,
                  CupertinoPageRoute(
                    builder: (_) => TerminalPage(
                      deviceName: p['name'],
                      deviceId: key,
                      allowed: s['terminalAllowed'] == true,
                      call: widget.call,
                    ),
                  ),
                );
              }),
            if (local) button(I.settings, '共享设置', () => go('settings')),
          ]),
          space,
          section('实时负载'),
          gap,
          Container(
            decoration: box(color: sheetTone),
            padding: const EdgeInsets.all(18),
            child: Row(
              children: [
                metric('CPU', percent(cpu), cpu?.toDouble(), blue),
                space,
                metric('内存', percent(ram), ram, green),
                space,
                metric(
                  '存储',
                  percent(disk),
                  disk,
                  adaptive(0xff8464dc, 0xffbba0ff),
                ),
              ],
            ),
          ),
          space,
          section('设备信息'),
          gap,
          panel([
            tile(I.cpu, '处理器', s['cpu'] ?? '系统未提供', null),
            tile(
              I.monitor,
              '型号与系统',
              [s['model'], s['os']].whereType<String>().join('  ·  '),
              null,
            ),
            tile(
              I.memoryStick,
              '内存',
              '${bytes(s['available'])} 可用，共 ${bytes(s['memory'])}',
              null,
            ),
            tile(
              I.hardDrive,
              '存储空间',
              '${bytes(s['free'])} 可用，共 ${bytes(s['total'])}',
              null,
            ),
            tile(I.fingerprint, '设备指纹', shortId(key), null),
          ]),
        ] else if (!paired)
          tile(I.link, '配对此设备', '向对方发送连接请求，或使用 8 位配对码', () => pair(p))
        else
          tile(I.refreshCw, '等待设备上线', '请确认两端网络互通，手机应用保持在前台。', refresh),
        if (!local && paired) ...[
          if (!online) ...[
            tile(I.send, '发送文件', '先加入传输列表，设备上线后自动发送', () => quickSend(key)),
            tile(
              I.messagesSquare,
              '聊天',
              '发送的消息会在设备上线后送达',
              () => go('chat', id: key),
            ),
          ],
          space,
          section('访问权限'),
          gap,
          panel([
            ..._accessOptions(p, key),
            tile(I.unlink, '取消配对', '停止这台设备访问本机文件', () async {
              if (await confirm('取消配对', '再次连接将需要新的配对码。')) {
                await run('forget', {'device': key});
                go('devices');
              }
            }, color: red),
          ]),
        ],
      ],
    );
  }

  List<Widget> _accessOptions(J p, String key) => [
    toggle(
      I.clipboardPaste,
      '允许对方获取本机剪贴板',
      '在线时，对方可随时获取当前复制的文字、图片和文件，无需逐次确认。',
      p['clipboardAllowed'] != false,
      (v) => run('clipboardGrant', {'device': key, 'enabled': v}),
    ),
    toggle(
      I.folderPen,
      '允许对方管理本机文件',
      '授权后对方可以上传、新建文件夹、重命名和移入回收站。',
      p['write'] == true,
      (v) => run('grant', {'device': key, 'write': v}),
    ),
    toggle(
      I.download,
      '自动接收文件',
      '文件和聊天附件自动保存，不覆盖已有文件。',
      p['autoReceive'] != false,
      (v) => run('autoReceive', {'device': key, 'enabled': v}),
    ),
    if (_canGrantTerminal(p))
      _terminalPermission(
        p['terminalAllowed'] == true,
        (v) => run('terminalGrant', {'device': key, 'enabled': v}),
      ),
  ];

  Widget toggle(
    IconData icon,
    String name,
    String tip,
    bool on,
    ValueChanged<bool> change,
  ) => tile(
    icon,
    name,
    tip,
    () => change(!on),
    titleLines: 2,
    end: paperMode
        ? Container(
            decoration: box(color: on ? ink : white, r: 4),
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
            child: txt(on ? '开' : '关', c: on ? onAccent : ink, bold: true),
          )
        : CupertinoSwitch(
            value: on,
            activeTrackColor: actionFill,
            onChanged: change,
          ),
  );

  Widget _appearance() {
    final selectedTheme = state['theme'] ?? 'system';
    final mode = darkMode ? '深色' : '浅色';
    return Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: txt('外观', bold: true)),
              txt(paperMode ? '高对比浅色' : '当前$mode', c: sub, size: 12),
            ],
          ),
          gap,
          Container(
            padding: const EdgeInsets.all(4),
            decoration: box(color: mist, border: paperMode),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final stack = constraints.maxWidth < 340;
                Widget option(String value, String label, IconData icon) {
                  final active = selectedTheme == value;
                  final color = active ? onAccent : ink;
                  final glyph = Icon(icon, color: color, size: 17);
                  final name = txt(label, c: color, size: 13, bold: active);
                  return Expanded(
                    child: Semantics(
                      selected: active,
                      child: Hit(
                        Container(
                          constraints: const BoxConstraints(minHeight: 48),
                          padding: const EdgeInsets.symmetric(vertical: 7),
                          decoration: active
                              ? box(
                                  color: paperMode ? ink : actionFill,
                                  r: 9,
                                  border: false,
                                )
                              : null,
                          child: stack
                              ? Column(children: [glyph, tiny, name])
                              : Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    glyph,
                                    tiny,
                                    Flexible(child: name),
                                  ],
                                ),
                        ),
                        () {
                          if (!active) run('display', {'theme': value});
                        },
                      ),
                    ),
                  );
                }

                return Row(
                  children: [
                    option('system', '跟随系统', I.monitor),
                    option('light', '浅色', I.sun),
                    option('dark', '深色', I.moon),
                  ],
                );
              },
            ),
          ),
          if (paperMode) ...[
            gap,
            Text('关闭墨水屏模式后会应用所选外观。', style: style(12, sub)),
          ],
        ],
      ),
    );
  }

  Widget settings() => ListView(
    padding: const EdgeInsets.only(bottom: 24),
    children: [
      panel([
        tile(I.monitorSmartphone, '设备名称', me['name'], () async {
          final value = await input('设备名称', '输入名称', initial: me['name']);
          if (value != null) run('name', {'name': value});
        }),
        tile(I.radio, '连接方式', network, () => go('network')),
        tile(I.fingerprint, '本机指纹', shortId(me['id']), null),
      ]),
      space,
      section('显示与电量'),
      gap,
      panel([
        _appearance(),
        line,
        toggle(
          I.bookOpen,
          '墨水屏模式',
          '黑白高对比、清晰边框和静态图标，减少屏幕刷新。',
          state['eink'] == true,
          (v) => toggleDisplay('eink', v),
        ),
        line,
        toggle(
          I.batteryCharging,
          '省电模式',
          '降低设备发现和负载刷新频率，传输期间继续更新进度。',
          state['powerSave'] == true,
          (v) => toggleDisplay('powerSave', v),
        ),
      ]),
      space,
      section('文件共享'),
      gap,
      panel([
        tile(
          I.folderSync,
          '文件夹同步',
          _conflictCount > 0 ? '有 $_conflictCount 个冲突待处理' : '管理单向与双向同步任务',
          () => go('folderSync'),
        ),
        tile(I.folderOpen, '共享目录', state['root'], () async {
          if (await confirm('更换共享目录', '已配对的设备都可以浏览新目录。请只选择你希望共享的文件夹。')) {
            await run('root');
          }
        }),
        tile(I.rotateCcw, '恢复默认目录', '原目录中的文件会保留', () async {
          if (await confirm('恢复默认目录', '恢复应用的 SyncDesk 目录，不移动已有文件。')) {
            await run('root', {'reset': true});
          }
        }),
        if (state['thumbnails'] == true)
          tile(
            I.images,
            '缩略图缓存',
            '${state['thumbnailCount'] ?? 0} 项 · ${bytes(state['thumbnailBytes'] ?? 0)}',
            () async {
              if (await confirm(
                '清理缩略图缓存',
                '只清除本机的预览缓存，下次浏览时会重新生成。原文件和下载记录都会保留。',
              )) {
                if (await run('clearThumbnails', {}, '已清理缩略图缓存') != null) {
                  _host._thumbnails.clear();
                }
              }
            },
          ),
        if (kIsWeb)
          tile(I.externalLink, '在资源管理器中定位', null, () => run('reveal')),
      ]),
      space,
      txt('远程写入需在设备详情中单独授权。Android 端退到后台后会暂停共享。', c: sub, size: 13, lines: 4),
      space,
      txt('硬传   0.4.0', size: 12, c: sub),
    ],
  );
  Future<void> nearby() async {
    if (state['adapter'] != null ||
        state['bluetooth'] == true ||
        state['wired'] == true) {
      if (!await confirm('切换到自动网络', '手机直连需要退出固定网卡模式。当前文件传输会暂停，重连后自动继续。')) {
        return;
      }
      await run('network');
    }
    if (!mounted) return;
    final done = await Navigator.push<bool>(
      context,
      CupertinoPageRoute(
        builder: (_) => NearbyPage(me: me, call: widget.call),
      ),
    );
    await run('refresh');
    if (done == true) go('devices');
  }

  Widget connections() {
    final wired = state['wired'] == true, bt = state['bluetooth'] == true;
    Widget option(
      IconData icon,
      String name,
      String tip, {
      String? adapter,
      bool usb = false,
      bool bluetooth = false,
    }) {
      final on = state['adapter'] == adapter && wired == usb && bt == bluetooth;
      return tile(
        icon,
        name,
        tip,
        () => run('network', {
          'adapter': adapter,
          'wired': usb,
          'bluetooth': bluetooth,
        }),
        end: Icon(
          on ? I.circleCheck : I.circle,
          color: on ? blue : sub,
          size: 21,
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.only(bottom: 26),
      children: [
        if (state['warning'] != null) ...[
          tile(
            I.info,
            '连接提示',
            state['warning'],
            null,
            color: adaptive(0xffac6610, 0xffffbf64),
          ),
          gap,
        ],
        panel([
          if (!kIsWeb && me['platform'] == 'Android')
            tile(I.smartphone, '手机直连', '蓝牙发现设备，自动协商并创建临时 Wi-Fi', nearby),
          option(
            I.network,
            '自动选择',
            '通过局域网和 VPN 发现设备。开启 USB 网络共享后优先走有线，拔线自动切回可用网络。',
          ),
          option(
            I.cable,
            '仅 USB 有线',
            '使用数据线连接电脑，在 Android 上开启 USB 网络共享。断开后暂停连接。',
            usb: true,
          ),
          option(
            I.bluetooth,
            '仅蓝牙网络',
            '先在手机开启蓝牙网络共享，再在另一端的系统蓝牙设置中加入个人区域网（PAN）。',
            bluetooth: true,
          ),
          if (!kIsWeb && me['platform'] == 'Android' && (wired || bt))
            tile(I.settings2, '打开网络共享设置', null, () => run('tetherSettings')),
          if (bt)
            tile(
              I.bluetoothConnected,
              '打开蓝牙设置',
              null,
              () => run('bluetoothSettings'),
            ),
        ]),
        space,
        section('设备中继'),
        gap,
        panel([
          toggle(
            I.waypoints,
            '允许本机中继',
            '让与本机直连且已配对的设备互相发现，并通过本机转发加密文件流量。双方仍需单独配对。',
            state['relay'] == true,
            (v) => run('relay', {'enabled': v}),
          ),
        ]),
        space,
        section(
          '指定网卡',
          action: iconBtn(I.refreshCw, '刷新', refresh, small: wide),
        ),
        gap,
        if ((state['networks'] as List).isEmpty)
          txt('暂无可用的局域网网卡', c: sub)
        else
          panel([
            for (final n in state['networks'])
              option(
                I.ethernetPort,
                n['name'],
                '${n['ip']}   /   ${n['mask']}',
                adapter: n['name'],
              ),
          ]),
        space,
        button(I.link, '通过 IP 地址连接', manual),
      ],
    );
  }
}
