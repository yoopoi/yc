part of '../main.dart';

/// Directory state belongs to a tab. Navigation to dashboard, chat and
/// transfers still uses the workspace history.
class _FileTab {
  _FileTab(this.number, this.place);
  final int number;
  final anchor = GlobalKey();
  final previous = <Place>[], next = <Place>[];
  Place place;
  String filter = '', order = 'name';
  bool grid = false, descending = false, selecting = false;
  Set<String> marks = {};
  String? recipient;

  void clearSelection() {
    marks.clear();
    selecting = false;
    recipient = null;
  }

  void save(_Workspace w) {
    filter = w.search.text;
    order = w.sort;
    grid = w.grid;
    descending = w.reverse;
    selecting = w.selecting;
    marks = Set.of(w.marked);
    recipient = w.preferred;
  }

  void restore(_Workspace w) {
    w.here = place;
    w.revision++;
    w.files = [];
    w.error = null;
    w.search.text = filter;
    w.query = filter.trim().toLowerCase();
    w.sort = order;
    w.grid = grid;
    w.reverse = descending;
    w.selecting = selecting;
    w.marked
      ..clear()
      ..addAll(marks);
    w.preferred = recipient;
  }
}

class _TabBook {
  _TabBook(this.nextId);
  final int Function() nextId;
  final opened = <_FileTab>[];
  _FileTab? current;
  final scroll = ScrollController();

  _FileTab create(Place place) {
    final tab = _FileTab(nextId(), place);
    opened.add(tab);
    return tab;
  }

  void reveal(_FileTab tab) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = tab.anchor.currentContext;
      if (ctx == null || !scroll.hasClients || current != tab) return;
      final box = ctx.findRenderObject();
      if (box != null && box.attached) {
        scroll.position.ensureVisible(
          box,
          alignment: .5,
          duration: reduceMotion
              ? Duration.zero
              : const Duration(milliseconds: 130),
        );
      }
    });
  }
}

extension _DesktopTabs on _Workspace {
  // Relative paths, including cut/copy, are valid only within one share.
  // Keep unrelated tabs intact even when the user is currently in settings.
  bool _discardLocations(Set<String> changed, Set<String> lost) {
    final discard = {...changed, ...lost};
    if (discard.isEmpty) return false;
    bool obsolete(Place p) =>
        lost.contains(p.device) ||
        (p.page == 'files' && changed.contains(p.device));
    history.removeWhere(obsolete);
    future.removeWhere(obsolete);
    if (discard.contains(clip?['device'])) clip = null;
    if (_drag.hover.value != null || _drag.payload != null) {
      _cancelExport();
    }
    _book.opened.removeWhere((t) => discard.contains(t.place.device));
    if (!_book.opened.contains(_book.current)) {
      _book.current = _book.opened.firstOrNull;
    }
    if (page != 'files' || !discard.contains(here.device)) return false;
    if (lost.contains(here.device)) {
      if (_isRight || _splitVisible) {
        _showTab(
          _book.current ??
              _book.create((
                page: 'files',
                device: me['id'] as String,
                path: '',
              )),
          record: false,
        );
      } else {
        go('devices', record: false);
      }
    } else {
      final root = (page: 'files', device: here.device, path: '');
      if (desktopFiles) {
        _showTab(_book.create(root), record: false);
      } else {
        go('files', id: root.device, record: false);
      }
      info('共享目录已更换，已返回新的根目录');
    }
    return true;
  }

  bool get desktopFiles => wide;
  bool get _inExplorer => desktopFiles && page == 'files';
  int get fileTabId => _book.current?.number ?? 0;
  bool get _hasPrevious =>
      _inExplorer && (_book.current?.previous.isNotEmpty ?? false);
  bool get _hasNext => _inExplorer && (_book.current?.next.isNotEmpty ?? false);

  void _rememberFiles() {
    if (page == 'files' && _book.current?.place == here) {
      _book.current?.save(this);
    }
  }

  void _showTab(_FileTab tab, {bool record = true, bool reveal = true}) {
    if (device(tab.place.device) == null) {
      info('设备已移除');
      return;
    }
    if (page == 'files' && _book.current == tab && here == tab.place) return;
    if (record && page != 'files') {
      history.add(here);
      future.clear();
    }
    _rememberFiles();
    searchFocus.unfocus();
    updateUI(() {
      if (!_isRight && page != 'files') _panes.rightFocused = false;
      _book.current = tab;
      tab.restore(this);
      _expandSearch = false;
    });
    if (reveal) _book.reveal(tab);
    load();
  }

  // Opening a device from outside the explorer never replaces a different
  // location. In-tab folder navigation only updates that tab's own stacks.
  void _goFiles(Place target, bool record) {
    final active = _book.current;
    if (page != 'files' ||
        active == null ||
        here != active.place ||
        here.device != target.device) {
      final existing = active?.place == target
          ? active
          : _book.opened.where((t) => t.place == target).firstOrNull;
      _showTab(existing ?? _book.create(target), record: record);
      return;
    }
    if (record && here != target) {
      active.previous.add(here);
      active.next.clear();
    }
    active.place = target;
    active.filter = '';
    active.clearSelection();
    active.order = sort;
    active.grid = grid;
    active.descending = reverse;
    updateUI(() => active.restore(this));
    load();
  }

  void openFileTab(String deviceId, String path) {
    if (device(deviceId) == null) {
      info('设备不可用');
      return;
    }
    _showTab(_book.create((page: 'files', device: deviceId, path: path)));
  }

  void _tabStep(bool backwards) {
    final active = _book.current!;
    final from = backwards ? active.previous : active.next;
    final destination = backwards ? active.next : active.previous;
    if (from.isEmpty) return;
    destination.add(here);
    _goFiles(from.removeLast(), false);
  }

  void _closeFileTab(_FileTab tab) {
    final index = _book.opened.indexOf(tab);
    if (index < 0) return;
    _book.opened.removeAt(index);
    if (tab != _book.current) {
      updateUI(() {});
      return;
    }
    _book.current = null;
    if (_book.opened.isEmpty) {
      if (_splitVisible) {
        _closeEmptyPane();
        return;
      }
      history.removeWhere((p) => p.page == 'files');
      future.clear();
      if (history.isNotEmpty) {
        jump(history.removeLast());
      } else {
        go('devices', record: false);
      }
      return;
    }
    _showTab(_book.opened[index.clamp(0, _book.opened.length - 1)]);
  }

  void _cycleTabs(int delta) {
    final all = _book.opened;
    if (all.length < 2) return;
    final i = all.indexWhere((t) => t == _book.current);
    _showTab(all[(i + delta) % all.length]);
  }

  void _navigateRail(String key, String? deviceId) {
    if (_inExplorer && key == 'detail' && _focusedPane != this) {
      _focusedPane._navigateRail(key, deviceId);
      return;
    }
    if (desktopFiles && key == 'files' && _book.current != null) {
      _showTab(_book.current!);
      return;
    }
    if (_inExplorer && key == 'detail' && deviceId != null) {
      final tab = _book.opened
          .where((t) => t.place.device == deviceId && t.place.path.isEmpty)
          .firstOrNull;
      if (tab != null) {
        _showTab(tab);
      } else {
        openFileTab(deviceId, '');
      }
      return;
    }
    go(key, id: deviceId);
  }

  Widget _localFolderRail() => _folderRailTarget(
    me,
    navRow('detail', '本机共享目录', I.folderOpen, deviceId: me['id']),
  );

  Widget _deviceRail(J d) {
    final name = d['name'] + _suffix(d);
    final icon = isMobilePlatform(d['platform']) ? I.smartphone : I.monitor;
    // A nearby device is only a pairing action, including in the file manager.
    // It must never become a tab, a drag target or a middle-click shortcut.
    if (d['paired'] != true) {
      final action = '与 $name 配对';
      final row = navRow(
        'detail',
        compactRail ? action : name,
        icon,
        deviceId: d['id'],
        onTap: () => pair(d),
        end: compactRail
            ? Icon(I.link, color: paperMode ? ink : blue, size: 14)
            : Padding(
                padding: const EdgeInsets.only(left: 5),
                child: txt('待配对', size: 12, c: blue, bold: true),
              ),
      );
      return compactRail ? row : hoverTip(action, row);
    }
    final row = navRow(
      'detail',
      name,
      icon,
      deviceId: d['id'],
      end: statusDot(d['online'] == true),
    );
    return _inExplorer ? _folderRailTarget(d, row) : row;
  }

  Widget _folderRailTarget(J d, Widget row) {
    return _dropZone(
      _dest('device', (page: 'files', device: d['id'], path: '')),
      GestureDetector(
        onTertiaryTapUp: (_) => _focusedPane.openFileTab(d['id'], ''),
        child: hoverTip('打开共享目录 · 中键新建标签页', row),
      ),
    );
  }

  bool _tabShortcut(HardwareKeyboard keys, LogicalKeyboardKey key) {
    if (!desktopFiles || !keys.isControlPressed) return false;
    if (key == LogicalKeyboardKey.keyT) {
      openFileTab(me['id'], '');
      return true;
    }
    final tab = _book.current;
    if (!_inExplorer || tab == null) return false;
    if (key == LogicalKeyboardKey.keyW) {
      _closeFileTab(tab);
    } else if (key == LogicalKeyboardKey.tab ||
        key == LogicalKeyboardKey.pageUp ||
        key == LogicalKeyboardKey.pageDown) {
      _cycleTabs(
        key == LogicalKeyboardKey.pageUp ||
                key == LogicalKeyboardKey.tab && keys.isShiftPressed
            ? -1
            : 1,
      );
    } else {
      return false;
    }
    return true;
  }

  Future<void> _chooseTab() async {
    final id = await popup<String>(
      '新建标签页',
      (ctx, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          tile(
            I.monitor,
            '本机共享目录',
            me['name'],
            () => Navigator.pop(ctx, me['id']),
          ),
          for (final d in pairedDevices)
            tile(
              isMobilePlatform(d['platform']) ? I.smartphone : I.monitor,
              d['name'] + _suffix(d),
              d['online'] == true
                  ? (d['stats']?['writable'] == true ? '可读写' : '只读')
                  : '离线',
              d['online'] == true ? () => Navigator.pop(ctx, d['id']) : null,
              end: statusDot(d['online'] == true),
            ),
          line,
          tile(I.plus, '添加设备', null, () => Navigator.pop(ctx, 'add')),
        ],
      ),
      watchDevices: true,
    );
    if (!mounted || id == null) return;
    if (id == 'add') {
      await addDevice();
      return;
    }
    openFileTab(id, '');
  }

  Future<void> _tabMenu(_FileTab tab) async {
    final option = await popup<String>(
      '标签页',
      (ctx, _) => Column(
        children: [
          tile(I.copy, '复制标签页', null, () => Navigator.pop(ctx, 'copy')),
          tile(I.columns2, '在另一窗格中打开', null, () => Navigator.pop(ctx, 'other')),
          if (_book.opened.length > 1)
            tile(
              I.panelsTopLeft,
              '关闭其他标签页',
              null,
              () => Navigator.pop(ctx, 'keep'),
            ),
          tile(I.x, '关闭标签页', null, () => Navigator.pop(ctx, 'close')),
        ],
      ),
    );
    if (!mounted || !_book.opened.contains(tab)) return;
    switch (option) {
      case 'other':
        _openAcross(tab.place.device, tab.place.path);
      case 'copy':
        openFileTab(tab.place.device, tab.place.path);
      case 'close':
        _closeFileTab(tab);
      case 'keep':
        _showTab(tab);
        updateUI(() => _book.opened.removeWhere((t) => t != tab));
    }
  }

  Widget _fileTab(_FileTab tab, double width) {
    final target = tab.place;
    final owner = device(target.device);
    final name = owner == null ? '设备不可用' : '${owner['name']}${_suffix(owner)}';
    final path = target.path;
    final active = tab == _book.current;
    final atRoot = path.isEmpty;
    final title = atRoot ? name : path.split('/').last;
    final remote = target.device != me['id'];
    final offline = owner?['online'] != true;
    final readOnly = remote && owner?['stats']?['writable'] != true;
    final muted = offline ? red : sub;
    final icon = atRoot
        ? (isMobilePlatform(owner?['platform']) ? I.smartphone : I.monitor)
        : I.folderClosed;
    final hint = atRoot ? '$name / 共享目录' : '$name / $path';
    return Padding(
      key: ValueKey('file-tab-${tab.number}'),
      padding: const EdgeInsets.only(right: 5),
      child: SizedBox(
        width: width,
        height: 44,
        key: tab.anchor,
        child: _dropZone(
          _dest('tab', target, tab: tab.number),
          GestureDetector(
            onTertiaryTapUp: (_) => _closeFileTab(tab),
            child: DecoratedBox(
              decoration: box(
                color: active ? sheetTone : canvasTone,
                r: 9,
                border: active || paperMode,
              ),
              child: Stack(
                children: [
                  if (active)
                    Positioned(
                      left: 0,
                      top: 11,
                      bottom: 11,
                      child: Container(
                        width: 3,
                        decoration: box(
                          r: 3,
                          color: paperMode ? ink : blue,
                          border: false,
                        ),
                      ),
                    ),
                  Row(
                    children: [
                      Expanded(
                        child: hoverTip(
                          hint,
                          Hit(
                            Padding(
                              padding: const EdgeInsets.only(left: 11),
                              child: Row(
                                children: [
                                  Icon(
                                    icon,
                                    size: 17,
                                    color: active ? blue : muted,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Column(
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        txt(
                                          title,
                                          bold: active,
                                          c: active ? blue : ink,
                                          size: 13,
                                        ),
                                        txt(
                                          offline
                                              ? '设备离线'
                                              : atRoot
                                              ? (remote ? '共享目录' : '本机共享目录')
                                              : name,
                                          c: muted,
                                          size: 11,
                                        ),
                                      ],
                                    ),
                                  ),
                                  if (readOnly && !offline)
                                    Icon(I.lockKeyhole, size: 12, color: sub),
                                ],
                              ),
                            ),
                            () => _showTab(tab),
                            secondary: () => _tabMenu(tab),
                            hint: '切换到 $hint',
                          ),
                        ),
                      ),
                      hoverTip(
                        '关闭标签页  Ctrl + W',
                        Hit(
                          SizedBox(
                            width: 28,
                            height: 32,
                            child: Icon(I.x, color: sub, size: 14),
                          ),
                          () => _closeFileTab(tab),
                          hint: '关闭标签页',
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _tabStrip() => Container(
    color: canvasTone,
    height: 56,
    padding: _splitVisible
        ? const EdgeInsets.symmetric(horizontal: 6, vertical: 6)
        : const EdgeInsets.fromLTRB(14, 6, 12, 6),
    child: Row(
      children: [
        Expanded(
          child: LayoutBuilder(
            builder: (c, b) {
              final count = _book.opened.length;
              final overflow = count > 1 && count * 130 + 42 > b.maxWidth;
              final minimum = (b.maxWidth - 113).clamp(95.0, 118.0);
              final width = count == 0
                  ? 158.0
                  : ((b.maxWidth - 42) / count - 5).clamp(minimum, 203.0);
              return Row(
                children: [
                  if (overflow)
                    iconBtn(
                      I.chevronLeft,
                      '上一个标签页',
                      () => _cycleTabs(-1),
                      small: true,
                    ),
                  Flexible(
                    child: SingleChildScrollView(
                      controller: _book.scroll,
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (final t in _book.opened) _fileTab(t, width),
                        ],
                      ),
                    ),
                  ),
                  if (overflow)
                    iconBtn(
                      I.chevronRight,
                      '下一个标签页',
                      () => _cycleTabs(1),
                      small: true,
                    ),
                  iconBtn(I.plus, '新建标签页', _chooseTab, small: true, c: blue),
                ],
              );
            },
          ),
        ),
        if (!_splitVisible || _isRight)
          iconBtn(
            _splitVisible ? I.panelRightClose : I.columns2,
            _splitVisible ? '隐藏右窗格  Ctrl + Shift + E' : '双窗格  Ctrl + Shift + E',
            _togglePanes,
            small: true,
            c: _splitVisible ? blue : sub,
          ),
        iconBtn(
          grid ? I.list : I.layoutGrid,
          '切换视图',
          () => updateUI(() => grid = !grid),
          small: true,
        ),
        iconBtn(I.ellipsis, '文件夹操作', folderActions, small: true),
      ],
    ),
  );
}
