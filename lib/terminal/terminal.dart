import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../ui/kit.dart' as ui;
import 'ssh_link.dart';

// Keep a stable theme identity between keystrokes: xterm clears its glyph
// cache whenever the theme object changes. Explicit RGB output is untouched.
final _dayConsole = _consolePalette(false);
final _nightConsole = _consolePalette(true);

TerminalTheme _consolePalette(bool dark) {
  Color pick(int day, int night) => Color(dark ? night : day);
  return TerminalTheme(
    cursor: pick(0xbb1766db, 0xbb9cc8ff),
    selection: pick(0x433c86f7, 0x664574ab),
    foreground: pick(0xff18283e, 0xffedf3fc),
    background: pick(0xffffffff, 0xff0b121e),
    black: pick(0xff142137, 0xff040912),
    red: pick(0xffae2438, 0xffff8790),
    green: pick(0xff006b48, 0xff75d8a5),
    yellow: pick(0xff805300, 0xfff5ce7b),
    blue: pick(0xff195fbf, 0xff81b7ff),
    magenta: pick(0xff833aa5, 0xffd69dff),
    cyan: pick(0xff006976, 0xff66d1e3),
    white: pick(0xff536176, 0xffdae4f4),
    brightBlack: pick(0xff667083, 0xff99aac3),
    brightRed: pick(0xffca263e, 0xffffa3aa),
    brightGreen: pick(0xff00754b, 0xff94f6bd),
    brightYellow: pick(0xff985500, 0xffffdf94),
    brightBlue: pick(0xff075fdc, 0xffa3cdff),
    brightMagenta: pick(0xff993599, 0xffeabbff),
    brightCyan: pick(0xff00737a, 0xff8eeaf8),
    brightWhite: pick(0xff35465f, 0xffffffff),
    searchHitBackground: const Color(0xffffed9d),
    searchHitBackgroundCurrent: const Color(0xffffb976),
    searchHitForeground: const Color(0xff222b3d),
  );
}

class TerminalPage extends StatefulWidget {
  const TerminalPage({
    super.key,
    required this.deviceName,
    required this.deviceId,
    required this.allowed,
    required this.call,
    this.createLink = SshLink.new,
  });

  final String deviceName;
  final String deviceId;
  final bool allowed;
  final TerminalCall call;
  final SshLink Function() createLink;

  @override
  State<TerminalPage> createState() => _TerminalPageState();
}

class _TerminalPageState extends State<TerminalPage>
    with WidgetsBindingObserver {
  final _selection = TerminalController();
  SshLink? _link;
  Terminal? _screen;
  String? _message;
  bool _failed = false;

  bool get _busy => _link != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.allowed) unawaited(_connect());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if ((_busy || _screen != null) &&
        (state == AppLifecycleState.hidden ||
            state == AppLifecycleState.paused ||
            state == AppLifecycleState.detached)) {
      _stop('应用已转入后台，终端已断开。');
    }
  }

  void _release() {
    _link?.close();
    _link = null;
  }

  void _stop(String message) {
    _release();
    _selection.clearSelection();
    setState(() {
      _screen = null;
      _message = message;
      _failed = false;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _release();
    _selection.dispose();
    super.dispose();
  }

  void _notice(String message) {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    showCupertinoDialog<void>(
      context: context,
      builder: (ctx) => CupertinoAlertDialog(
        content: Text(message),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('好'),
          ),
        ],
      ),
    );
  }

  Future<void> _clipboard(Terminal screen) async {
    try {
      final selection = _selection.selection;
      if (selection != null) {
        await Clipboard.setData(
          ClipboardData(text: screen.buffer.getText(selection)),
        );
        if (mounted && _screen == screen) _selection.clearSelection();
      } else {
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        if (!mounted || !_busy || _screen != screen) return;
        final text = data?.text;
        if (text == null || text.isEmpty) {
          _notice('剪贴板中没有文字。');
        } else {
          screen.paste(text);
        }
      }
    } on PlatformException {
      _notice('无法访问剪贴板。');
    }
  }

  Future<void> _connect() async {
    if (_busy) return;
    final link = widget.createLink();
    setState(() {
      _link = link;
      _failed = false;
      _message = null;
    });
    String result;
    var failed = false;
    try {
      final exitCode = await link.run(
        deviceId: widget.deviceId,
        call: widget.call,
        onReady: () {
          if (!mounted || _link != link) return;
          link.terminal.onRejectedInput = () =>
              _notice('只可粘贴不含换行和控制字符的单行文本，最多 8192 个字符。');
          setState(() => _screen = link.terminal);
        },
      );
      result = exitCode == null ? '连接已断开' : '终端已退出 · 退出码 $exitCode';
    } catch (error) {
      failed = true;
      result = connectionError(error);
    }
    if (!mounted || _link != link) return;
    _release();
    FocusScope.of(context).unfocus();
    setState(() {
      _message = result;
      _failed = failed;
    });
  }

  @override
  Widget build(BuildContext context) {
    final screen = _screen;
    final brightness = MediaQuery.platformBrightnessOf(context);
    final connected = screen != null;
    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _release();
      },
      child: CupertinoPageScaffold(
        backgroundColor: ui.mist,
        child: SafeArea(
          child: Column(
            children: [
              Row(
                children: [
                  CupertinoButton(
                    minimumSize: const Size.square(48),
                    padding: EdgeInsets.zero,
                    onPressed: () => Navigator.of(context).maybePop(),
                    child: Icon(
                      CupertinoIcons.back,
                      color: ui.ink,
                      semanticLabel: '返回',
                    ),
                  ),
                  Expanded(
                    child: Text(
                      connected ? widget.deviceName : '远程终端',
                      style: TextStyle(
                        color: ui.ink,
                        fontWeight: FontWeight.w600,
                        fontSize: 17,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (screen != null)
                    ListenableBuilder(
                      listenable: _selection,
                      builder: (_, _) {
                        final copy = _selection.selection != null;
                        if (!copy && !_busy) return const SizedBox.shrink();
                        return CupertinoButton(
                          minimumSize: const Size.square(48),
                          padding: EdgeInsets.zero,
                          onPressed: () => _clipboard(screen),
                          child: Icon(
                            copy
                                ? CupertinoIcons.doc_on_doc
                                : CupertinoIcons.doc_on_clipboard,
                            color: ui.blue,
                            size: 21,
                            semanticLabel: copy ? '复制所选文字' : '粘贴',
                          ),
                        );
                      },
                    ),
                  if (_busy || connected)
                    CupertinoButton(
                      minimumSize: const Size.square(48),
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      onPressed: () => _stop(connected ? '终端已断开。' : '已取消连接。'),
                      child: Text(
                        connected ? (_busy ? '断开' : '关闭') : '取消',
                        style: TextStyle(fontSize: 15, color: ui.blue),
                      ),
                    ),
                ],
              ),
              if (screen != null) ...[
                Expanded(
                  child: TerminalView(
                    screen,
                    controller: _selection,
                    theme: ui.darkMode ? _nightConsole : _dayConsole,
                    keyboardAppearance: brightness,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                    textStyle: const TerminalStyle(fontSize: 14, height: 1.3),
                    autofocus: true,
                    readOnly: !_busy,
                    deleteDetection: true,
                  ),
                ),
                if (_busy)
                  TerminalKeys(terminal: screen)
                else
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      _message ?? '连接已断开',
                      style: TextStyle(color: ui.ink, fontSize: 14),
                    ),
                  ),
              ] else
                Expanded(child: _entry()),
            ],
          ),
        ),
      ),
    );
  }

  Widget _entry() {
    final needsAccess = !widget.allowed && !_busy && _message == null;
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 28, 20, 32),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: DecoratedBox(
              decoration: ui.box(color: ui.sheetTone),
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: ui.box(color: ui.pale, border: false),
                          child: Icon(
                            CupertinoIcons.chevron_left_slash_chevron_right,
                            color: ui.blue,
                            size: 24,
                          ),
                        ),
                        ui.gap,
                        Expanded(
                          child: ui.txt(
                            widget.deviceName,
                            bold: true,
                            size: 19,
                            lines: 2,
                          ),
                        ),
                      ],
                    ),
                    ui.space,
                    ui.line,
                    ui.space,
                    Semantics(
                      liveRegion: true,
                      child: Row(
                        children: [
                          if (_busy && !ui.reduceMotion) ...[
                            CupertinoActivityIndicator(color: ui.blue),
                            ui.gap,
                          ],
                          Expanded(
                            child: Text(
                              _busy
                                  ? '正在建立加密连接…'
                                  : needsAccess
                                  ? '需要电脑授权'
                                  : _message ?? '终端已断开。',
                              style: ui.style(
                                16,
                                _failed ? ui.red : ui.ink,
                                FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    ui.gap,
                    Text(
                      needsAccess
                          ? '在电脑端打开这台手机的设备详情，开启「允许远程终端」，再点下方按钮连接。'
                          : '终端以电脑当前用户的权限运行，可以访问共享目录外的文件。离开此页或切到后台会断开连接。',
                      style: ui.style(14, ui.sub),
                    ),
                    if (!_busy) ...[
                      ui.space,
                      ui.button(
                        CupertinoIcons.arrow_clockwise,
                        needsAccess ? '已授权，连接终端' : '重新连接',
                        _connect,
                        primary: true,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class TerminalKeys extends StatelessWidget {
  const TerminalKeys({super.key, required this.terminal});
  final Terminal terminal;

  @override
  Widget build(BuildContext context) {
    MediaQuery.platformBrightnessOf(context);
    final keys = <String, VoidCallback>{
      'Ctrl+C': () => terminal.charInput(99, ctrl: true),
      'Esc': () => terminal.keyInput(TerminalKey.escape),
      'Tab': () => terminal.keyInput(TerminalKey.tab),
      '←': () => terminal.keyInput(TerminalKey.arrowLeft),
      '↑': () => terminal.keyInput(TerminalKey.arrowUp),
      '↓': () => terminal.keyInput(TerminalKey.arrowDown),
      '→': () => terminal.keyInput(TerminalKey.arrowRight),
      'Enter': () => terminal.keyInput(TerminalKey.enter),
      'Ctrl+L': () => terminal.charInput(108, ctrl: true),
      'Ctrl+D': () => terminal.charInput(100, ctrl: true),
    };
    return SizedBox(
      height: 56,
      child: ListView.separated(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        scrollDirection: Axis.horizontal,
        itemCount: keys.length,
        separatorBuilder: (_, _) => const SizedBox(width: 6),
        itemBuilder: (_, index) {
          final label = keys.keys.elementAt(index);
          return CupertinoButton(
            color: ui.adaptive(0xffe3ebf6, 0xff283950),
            minimumSize: const Size.square(48),
            padding: const EdgeInsets.symmetric(horizontal: 10),
            onPressed: keys[label],
            child: Text(label, style: TextStyle(fontSize: 15, color: ui.ink)),
          );
        },
      ),
    );
  }
}
