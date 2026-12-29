part of '../main.dart';

// Keep the disconnect control above the Navigator so that a preview, a
// modal dialog or a second file pane cannot obscure an active shell.
class _TerminalSurface extends StatefulWidget {
  const _TerminalSurface({required this.child});
  final Widget child;

  @override
  State<_TerminalSurface> createState() => _TerminalSurfaceState();
}

typedef _Shell = ({String device, String session, String name});

class _TerminalSurfaceState extends State<_TerminalSurface> {
  _Shell? current;
  String? stopping;
  Future<void> Function()? stop;

  void sync(_Workspace workspace, J? session) {
    final _Shell? next = session == null || session['status'] != 'active'
        ? null
        : (
            device: session['device'],
            session: session['session'],
            name: session['name'],
          );
    if (current == next) return;
    setState(() => current = next);
    stop = next == null
        ? null
        : () async {
            if (!workspace.mounted ||
                current != next ||
                stopping == next.session) {
              return;
            }
            setState(() => stopping = next.session);
            try {
              await workspace.run('terminalStop', {
                'device': next.device,
                'session': next.session,
              });
            } finally {
              if (mounted && stopping == next.session) {
                setState(() => stopping = null);
              }
            }
          };
  }

  @override
  Widget build(BuildContext context) {
    final shell = current;
    return Column(
      children: [
        if (shell != null)
          Semantics(
            liveRegion: true,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
              decoration: box(
                color: paperMode ? white : pale,
                r: 0,
                border: paperMode,
              ),
              child: Row(
                children: [
                  Icon(I.terminal, color: paperMode ? ink : blue, size: 19),
                  gap,
                  Expanded(
                    child: txt(
                      '远程终端已连接  ·  ${shell.name}',
                      size: 13,
                      bold: true,
                      lines: 2,
                    ),
                  ),
                  tiny,
                  button(
                    I.unplug,
                    stopping == shell.session ? '断开中' : '断开',
                    stop!,
                    color: red,
                    compact: true,
                  ),
                ],
              ),
            ),
          ),
        Expanded(child: widget.child),
      ],
    );
  }
}

extension _TerminalAccess on _Workspace {
  void _syncTerminal() {
    if (devices.isEmpty || me['platform'] != 'Windows') return;
    context.findAncestorStateOfType<_TerminalSurfaceState>()?.sync(
      this,
      state['terminalSession'] as J?,
    );
  }

  bool _canGrantTerminal(J peer) =>
      !chatOnly && me['platform'] == 'Windows' && peer['platform'] == 'Android';

  Widget _terminalPermission(bool enabled, ValueChanged<bool>? change) {
    const title = '允许这台手机使用远程终端';
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(I.terminal, color: paperMode ? ink : blue, size: 19),
              gap,
              Expanded(
                child: Text(title, style: style(14, ink, FontWeight.w600)),
              ),
              tiny,
              Semantics(
                label: title,
                child: paperMode
                    ? Hit(
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 9,
                          ),
                          decoration: box(color: enabled ? ink : white, r: 4),
                          child: txt(
                            enabled ? '开' : '关',
                            c: enabled ? onAccent : ink,
                            bold: true,
                          ),
                        ),
                        change == null ? null : () => change(!enabled),
                      )
                    : CupertinoSwitch(
                        value: enabled,
                        activeTrackColor: actionFill,
                        onChanged: change,
                      ),
              ),
            ],
          ),
          tiny,
          Text(
            '开启后会记住授权。手机可随时以当前 Windows 账户执行命令，包括读取、修改和删除共享目录以外的文件，无需再次确认。',
            style: style(13, sub),
          ),
        ],
      ),
    );
  }
}
