part of '../main.dart';

typedef _Destination = ({String scope, String owner, String path, int tab});
typedef _Hover = ({_Destination zone, int count, String? problem});

/// Snapshot the source selection on drag start. The user can then hover over
/// another tab to change the visible directory without changing the payload.
class _Dragged {
  _Dragged(this.file, this.workspace);
  final J file;
  final _Workspace workspace;
  late int sourceTab;
  late List<J> items = _capture();
  List<J> _capture() {
    final owner = file['device'];
    if (!workspace.marked.contains(file['path'])) return [file];
    return [
      for (final f in workspace.files)
        if (workspace.marked.contains(f['path'])) {...f, 'device': owner},
    ];
  }
}

class _DragSession {
  final hover = ValueNotifier<_Hover?>(null);
  final tickets = <int, _Destination>{};
  _Dragged? payload;
  int? pointer;
  Timer? switchTimer;
  bool cancelled = false;
  void clear() {
    switchTimer?.cancel();
    hover.value = null;
  }

  void dispose() {
    switchTimer?.cancel();
    hover.dispose();
  }
}

extension _FileDrop on _Workspace {
  void _cancelExport({bool native = false}) {
    _drag.cancelled = true;
    _drag.clear();
    _drag.payload = null;
    final pointer = _drag.pointer;
    _drag.pointer = null;
    if (pointer != null) WidgetsBinding.instance.cancelPointer(pointer);
    if (!native) sendExport(jsonEncode({'kind': 'cancel'}));
  }

  _Destination _dest(String scope, Place target, {int? tab}) => (
    scope: scope,
    owner: target.device,
    path: target.path,
    tab: tab ?? fileTabId,
  );

  String _dropName(_Destination d) {
    final owner = device(d.owner)?['name'] ?? '设备';
    return d.path.isEmpty ? '$owner / 共享目录' : '$owner / ${d.path}';
  }

  String? _dropProblem(_Destination d, List<J>? items) {
    final target = device(d.owner);
    if (target == null ||
        target['online'] != true ||
        target['paired'] != true) {
      return '目标设备离线或未配对';
    }
    if (d.owner != me['id'] && target['stats']?['writable'] != true) {
      return '目标只读，请在对方的设备详情中开启文件管理权限';
    }
    // A tab has its own explicit destination even during the list request
    // caused by hovering over it. The engine rechecks it before copying.
    if (d.scope == 'directory' || d.scope == 'entry') {
      if (loading) return '请等待目录读取完成';
      if (error != null) return '目标目录不可用，请先刷新';
    }
    if (d.scope == 'tab' && d.tab == fileTabId && error != null) {
      return '目标目录不可用，请先刷新';
    }
    if (items == null) return null;
    if (items.isEmpty) return '未选择文件';
    final source = items.first['device'];
    if (device(source)?['online'] != true) return '来源设备已离线';
    if (source != d.owner) return null;
    String canonical(String s) =>
        target['platform'] == 'Windows' ? s.toLowerCase() : s;
    final folder = canonical(d.path);
    for (final item in items) {
      final path = canonical(item['path']);
      final slash = path.lastIndexOf('/');
      if (d.tab == _drag.payload?.sourceTab &&
          folder == (slash < 0 ? '' : path.substring(0, slash))) {
        return '文件已在此目录中';
      }
      if (item['dir'] == true &&
          (folder == path || folder.startsWith('$path/'))) {
        return '不能将文件夹复制到自身或其子目录';
      }
    }
    return null;
  }

  void _hoverDrop(_Destination zone, int count, [List<J>? files]) {
    if (!mounted || _drag.cancelled) return;
    final previous = _drag.hover.value;
    final problem = _dropProblem(zone, files);
    if (previous?.zone == zone &&
        previous?.count == count &&
        previous?.problem == problem) {
      return;
    }
    _drag.clear();
    _drag.hover.value = (zone: zone, count: count, problem: problem);
    if (zone.scope == 'tab' && zone.tab != fileTabId) {
      _drag.switchTimer = Timer(const Duration(milliseconds: 620), () {
        if (!mounted || _drag.hover.value?.zone != zone || !_inExplorer) return;
        final tab = _book.opened.where((t) => t.number == zone.tab).firstOrNull;
        if (tab != null) _showTab(tab, reveal: false);
      });
    }
  }

  Future<void> _receiveDrop(
    _Destination target, {
    List<J>? items,
    String? token,
  }) async {
    if (!mounted) return;
    _drag.clear();
    if (_drag.cancelled || ModalRoute.of(context)?.isCurrent != true) return;
    final issue = _dropProblem(target, items);
    if (issue != null) {
      info(issue);
      return;
    }
    final name = _dropName(target);
    final result = await _copyWithConflicts('dropTransfer', {
      'to': target.owner,
      'toShare': ?_scopeOf(target.owner),
      'folder': target.path,
      'token': ?token,
      'items': ?items,
    });
    if (result == null || !mounted || result['count'] == 0) return;
    final n = result['count'] ?? items?.length ?? 1;
    final skipped = result['skipped'] ?? 0;
    final suffix = skipped > 0 ? ' · 已跳过 $skipped 项' : '';
    final batch = result['batch'];
    final already = tasks.where((t) => batch != null && t['batch'] == batch);
    final failed = already.where((t) => t['state'] == 'error').firstOrNull;
    if (failed != null) {
      info(failed['error'] ?? '复制失败，请查看传输记录');
    } else if (already.length == n &&
        already.every((t) => t['state'] == 'complete')) {
      info('已复制 $n 项到 $name$suffix');
    } else {
      info('已加入传输列表 · $n 项 → $name$suffix');
    }
  }

  void _externalDrop(String raw) {
    if (!mounted) return;
    try {
      final event = jsonDecode(raw) as J;
      final kind = event['kind'];
      if (kind == 'exportStarted') {
        _cancelExport(native: true);
        return;
      }
      if (kind == 'exportStatus') {
        info(event['message'] ?? '无法拖出，请重试');
        return;
      }
      if (kind == 'leave' || kind == 'error') {
        _drag.clear();
        if (kind == 'error') info(event['error'] ?? '无法读取拖入的文件');
        return;
      }
      final serial = event['serial'] as int?;
      final claimed = kind == 'drop' ? _drag.tickets.remove(serial) : null;
      if ((!_inExplorer && page != 'chat') ||
          ModalRoute.of(context)?.isCurrent != true) {
        _drag.clear();
        return;
      }
      _drag.cancelled = false;
      final position = Offset(
        (event['x'] as num).toDouble(),
        (event['y'] as num).toDouble(),
      );
      final result = HitTestResult();
      WidgetsBinding.instance.hitTestInView(
        result,
        position,
        View.of(context).viewId,
      );
      final dest = result.path
          .map((e) => e.target)
          .whereType<RenderMetaData>()
          .map((box) => box.metaData)
          .whereType<_Destination>()
          .firstOrNull;
      if (kind == 'prepare' && serial != null) {
        _drag.clear();
        while (_drag.tickets.length >= 16) {
          _drag.tickets.remove(_drag.tickets.keys.first);
        }
        if (dest != null) _drag.tickets[serial] = dest;
        return;
      }
      if (kind == 'drop' && serial != null && dest != claimed) {
        _drag.clear();
        info('投放位置已改变，请重新拖入');
        return;
      }
      if (dest == null) {
        _drag.clear();
        if (kind == 'drop') {
          info(page == 'chat' ? '请先打开会话，再将文件拖到消息区' : '请拖到目录、文件夹或标签页上');
        }
        return;
      }
      if (dest.scope == 'chat') {
        final count = event['count'] as int? ?? 1;
        final problem = _chatDropProblem(dest, count);
        if (kind == 'over') {
          _drag.hover.value = (zone: dest, count: count, problem: problem);
        } else if (kind == 'drop') {
          _drag.clear();
          if (problem != null || claimed != dest || event['token'] is! String) {
            info(problem ?? '会话已改变，请重新拖入');
            return;
          }
          unawaited(_receiveChatDrop(dest, event['token']));
        }
        return;
      }
      if (kind == 'over') {
        _paneForTab(dest.tab)._hoverDrop(dest, event['count'] as int? ?? 1);
      } else if (kind == 'drop' && event['token'] is String) {
        _paneForTab(
          dest.tab,
        )._receiveDrop(dest, token: event['token'] as String);
      }
    } catch (_) {
      _drag.clear();
    }
  }

  String? _chatDropProblem(_Destination dest, int count) {
    if (page != 'chat' ||
        here.device.isEmpty ||
        here.device != dest.owner ||
        revision != dest.tab ||
        !_hasChatAction(ChatFileAction.drop) ||
        (!local && device(dest.owner)?['paired'] != true)) {
      return '会话已改变，请重新拖入';
    }
    if (count > 40) return '每次最多发送 40 个文件';
    return null;
  }

  Future<void> _receiveChatDrop(_Destination dest, String token) async {
    final name = _chatName(dest.owner);
    info('正在为 $name 准备附件');
    final sent = await run('chatDrop', {'device': dest.owner, 'token': token});
    if (sent != null && mounted && sent['count'] > 0) {
      info('已将 ${sent['count']} 个附件加入与 $name 的会话');
    }
  }

  Widget _dropZone(_Destination target, Widget child) {
    return MetaData(
      metaData: target,
      behavior: HitTestBehavior.opaque,
      child: DragTarget<_Dragged>(
        hitTestBehavior: HitTestBehavior.opaque,
        onMove: (event) =>
            _hoverDrop(target, event.data.items.length, event.data.items),
        onLeave: (_) {
          if (mounted && _drag.hover.value?.zone == target) _drag.clear();
        },
        onAcceptWithDetails: (event) =>
            _receiveDrop(target, items: event.data.items),
        builder: (_, _, _) => ValueListenableBuilder(
          valueListenable: _drag.hover,
          child: child,
          builder: (ctx, h, body) {
            final on = h?.zone == target;
            final c = paperMode
                ? ink
                : h?.problem == null
                ? blue
                : red;
            return DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: on
                  ? BoxDecoration(
                      border: Border.all(width: 2, color: c),
                      color: c.withValues(alpha: .08),
                      borderRadius: BorderRadius.circular(8),
                    )
                  : const BoxDecoration(),
              child: body,
            );
          },
        ),
      ),
    );
  }

  Widget directoryDropZone(Widget child) =>
      _dropZone(_dest('directory', here), child);
  Widget pathDropZone(String path, Widget child) => _dropZone(
    _dest('crumb', (page: 'files', device: here.device, path: path)),
    child,
  );

  Widget draggableEntry(J file, Widget child) {
    if (!desktopFiles) return child;
    final payload = _Dragged(file, this);
    final folder = file['dir'] == true;
    final count = marked.contains(file['path']) ? marked.length : 1;
    void finish() {
      // Draggable may rebuild on the next state poll before pointer-up.
      // Its callback can therefore be attached to a newer row widget.
      if (mounted && _drag.payload?.workspace == this) {
        sendExport(jsonEncode({'kind': 'end'}));
        _drag.payload = null;
        _drag.pointer = null;
        _drag.clear();
        _drag.cancelled = false;
      }
    }

    final draggable = Draggable<_Dragged>(
      key: ValueKey((file['device'], file['path'])),
      allowedButtonsFilter: (buttons) => buttons == kPrimaryButton,
      maxSimultaneousDrags: 1,
      data: payload,
      dragAnchorStrategy: pointerDragAnchorStrategy,
      onDragStarted: () {
        _drag.cancelled = false;
        _drag.payload = payload;
        payload.sourceTab = fileTabId;
        // Capture even if the first movement is outside a drop target.
        final items = payload.items = payload._capture();
        if (kIsWeb && items.isNotEmpty && items.length <= 512) {
          sendExport(jsonEncode({'kind': 'start', 'items': items}));
        }
      },
      onDraggableCanceled: (_, _) => finish(),
      onDragCompleted: finish,
      feedback: Transform.translate(
        offset: const Offset(14, 14),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 240),
          decoration: box(r: 10, color: sheetTone),
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                count > 1
                    ? I.files
                    : folder
                    ? I.folderClosed
                    : I.file,
                size: 18,
                color: blue,
              ),
              gap,
              Flexible(
                child: txt(
                  count > 1 ? '$count 个项目' : file['name'],
                  bold: true,
                  size: 13,
                ),
              ),
            ],
          ),
        ),
      ),
      child: child,
    );
    final tracked = Listener(
      onPointerDown: (event) {
        if (event.buttons == kPrimaryButton) _drag.pointer = event.pointer;
      },
      child: draggable,
    );
    return folder
        ? _dropZone(
            _dest('entry', (
              page: 'files',
              device: file['device'],
              path: file['path'],
            )),
            tracked,
          )
        : tracked;
  }

  Widget _dropBanner() => Positioned(
    bottom: 72,
    left: 24,
    right: 24,
    child: IgnorePointer(
      child: ValueListenableBuilder(
        valueListenable: _drag.hover,
        builder: (_, hover, _) {
          if (hover == null) {
            final progress = state['export'];
            if (progress is! J) return const SizedBox.shrink();
            final name = progress['name'] ?? '正在准备文件';
            final label = progress['waiting'] == true ? '等待重连' : '拖出到 Windows';
            final total = progress['total'] as int;
            final done = progress['done'] as int;
            return Center(
              child: Container(
                constraints: const BoxConstraints(maxWidth: 390),
                padding: const EdgeInsets.all(14),
                decoration: box(color: sheetTone, r: 12),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Icon(I.folderOutput, size: 18, color: blue),
                        gap,
                        Expanded(child: txt('$label · $name', bold: true)),
                        if (total > 0)
                          txt(
                            '${bytes(done)} / ${bytes(total)}',
                            c: sub,
                            size: 12,
                          ),
                      ],
                    ),
                    if (total > 0) ...[gap, bar(done / total)],
                  ],
                ),
              ),
            );
          }
          final ok = hover.problem == null;
          return Center(
            child: Container(
              constraints: const BoxConstraints(maxWidth: 580),
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
              decoration: box(
                color: paperMode
                    ? ink
                    : ok
                    ? actionFill
                    : adaptive(0xffb52c36, 0xffac2631),
                border: false,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(ok ? I.copyPlus : I.ban, size: 18, color: onAccent),
                  gap,
                  Flexible(
                    child: txt(
                      hover.problem ??
                          '复制 ${hover.count} 项到 ${_dropName(hover.zone)}',
                      c: onAccent,
                      size: 14,
                      bold: true,
                      lines: 2,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    ),
  );
}
