part of '../main.dart';

/// Pane focus controls keyboard shortcuts and the device rail. Drop targets
/// always use their own pane, even when the source still has keyboard focus.
class _FilePanes {
  final right = GlobalKey<_Workspace>();
  int serial = 0;
  bool split = false, rightFocused = false;
  double ratio = .5;
  Place? openOnRight;
}

extension _SplitExplorer on _Workspace {
  bool get _splitVisible => _host._inExplorer && _host._panes.split;
  _Workspace? get _right => _host._panes.right.currentState;
  _Workspace get _focusedPane =>
      _splitVisible && _host._panes.rightFocused ? _right ?? _host : _host;

  _Workspace _paneForTab(int id) {
    final right = _right;
    return _splitVisible &&
            right != null &&
            right._book.opened.any((t) => t.number == id)
        ? right
        : _host;
  }

  void _focusPane(bool right) {
    final panes = _host._panes;
    if (!_splitVisible || right == panes.rightFocused) return;
    _focusedPane.searchFocus.unfocus();
    _host.updateUI(() => panes.rightFocused = right);
  }

  void _togglePanes() {
    final panes = _host._panes;
    if (_drag.payload != null || _drag.hover.value != null) _cancelExport();
    _right?.searchFocus.unfocus();
    _host.updateUI(() {
      panes.split = !panes.split;
      panes.rightFocused = false;
    });
  }

  // The right workspace stays mounted when hidden. It has no independent
  // polling loop, keyboard handler, drag bridge or system lifecycle listener.
  void _restoreRight() {
    final requested = _host._panes.openOnRight;
    _host._panes.openOnRight = null;
    if (requested != null) {
      openFileTab(requested.device, requested.path);
    } else if (_book.current == null) {
      final peer = _host.local
          ? online.where((d) => d['paired'] == true).firstOrNull
          : null;
      openFileTab(peer?['id'] ?? me['id'], '');
    } else {
      _book.reveal(_book.current!);
      load(silent: files.isNotEmpty);
    }
  }

  void _openAcross(String owner, String path) {
    if (!mounted || !_inExplorer || device(owner) == null) return;
    if (!_splitVisible) {
      searchFocus.unfocus();
      _host.updateUI(() {
        _panes.openOnRight = (page: 'files', device: owner, path: path);
        _panes.split = true;
        _panes.rightFocused = true;
      });
      return;
    }
    final destination = _isRight ? _host : _right;
    _focusPane(!_isRight);
    destination?.openFileTab(owner, path);
  }

  // Closing the last left tab promotes all right tabs, including their
  // individual history stacks and the current selection.
  void _closeEmptyPane() {
    final right = _right!;
    right._rememberFiles();
    final active = right._book.current;
    if (!_isRight && active != null) _book.opened.addAll(right._book.opened);
    right.revision++;
    right._book.opened.clear();
    right._book.current = null;
    right.files = [];
    right.here = (page: 'devices', device: '', path: '');
    _togglePanes();
    if (!_isRight && active != null) _showTab(active);
  }

  void _focusPaneSearch() {
    // On a narrow pane the field replaces navigation controls. Request
    // focus after the rebuild, when the field can receive text input.
    updateUI(() => _expandSearch = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_splitVisible || _focusedPane != this) return;
      searchFocus.requestFocus();
      search.selection = TextSelection(
        baseOffset: 0,
        extentOffset: search.text.length,
      );
    });
  }

  Widget _paneLayout(Widget Function() single) {
    if (!_splitVisible && _right == null) return single();
    return LayoutBuilder(
      builder: (context, bounds) {
        final split = _splitVisible;
        const gutter = 12.0;
        final room = bounds.maxWidth - gutter;
        // Leave space for two compact command bars at the desktop breakpoint.
        final min = (room / 2).clamp(0.0, 338.0);
        final left = split
            ? (room * _panes.ratio).clamp(min, room - min)
            : bounds.maxWidth;
        return Row(
          children: [
            SizedBox(width: left, child: split ? _splitPane() : single()),
            if (split)
              MouseRegion(
                cursor: SystemMouseCursors.resizeColumn,
                child: GestureDetector(
                  key: const ValueKey('pane-divider'),
                  behavior: HitTestBehavior.opaque,
                  onDoubleTap: () => updateUI(() => _panes.ratio = .5),
                  onHorizontalDragUpdate: (event) {
                    final next =
                        (_panes.ratio * room).clamp(min, room - min) +
                        event.delta.dx;
                    updateUI(
                      () => _panes.ratio = next.clamp(min, room - min) / room,
                    );
                  },
                  child: SizedBox(
                    width: gutter,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        Container(width: 1, color: edge),
                        Container(
                          height: 46,
                          width: 4,
                          decoration: box(
                            color: sub.withValues(alpha: .55),
                            border: false,
                            r: 3,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            Expanded(
              child: Workspace._right(
                key: _panes.right,
                call: widget.call,
                owner: this,
                visible: split,
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _splitPane() {
    final focused = _host._panes.rightFocused == _isRight;
    return Listener(
      key: ValueKey(_isRight ? 'file-pane-right' : 'file-pane-left'),
      behavior: HitTestBehavior.opaque,
      onPointerDown: (_) => _focusPane(_isRight),
      child: Focus(
        canRequestFocus: false,
        onFocusChange: (hasFocus) {
          if (hasFocus) _focusPane(_isRight);
        },
        child: Column(
          children: [
            _tabStrip(),
            Container(
              height: 54,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                color: sheetTone,
                border: Border(
                  top: BorderSide(color: focused ? blue : edge, width: 2),
                  bottom: BorderSide(color: edge),
                ),
              ),
              child: LayoutBuilder(
                builder: (_, bounds) => _paneBar(bounds.maxWidth),
              ),
            ),
            Expanded(
              child: Padding(
                padding: EdgeInsets.only(
                  left: _isRight ? 0 : 10,
                  right: _isRight ? 10 : 0,
                  top: 10,
                ),
                child: explorer(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _paneBar(double width) {
    final narrow = width < 470;
    final expanded = narrow && (_expandSearch || query.isNotEmpty);
    return Row(
      children: [
        if (!_isRight && MediaQuery.sizeOf(context).width >= 920)
          iconBtn(
            I.panelLeft,
            compactRail ? '展开导航栏' : '收起导航栏',
            () => updateUI(() => _collapsed = !_collapsed),
            small: true,
          ),
        if (!expanded) ...[
          iconBtn(
            I.arrowLeft,
            '后退  Alt + ←',
            _hasPrevious ? () => _tabStep(true) : null,
            small: true,
          ),
          iconBtn(
            I.arrowRight,
            '前进  Alt + →',
            _hasNext ? () => _tabStep(false) : null,
            small: true,
          ),
          iconBtn(I.refreshCw, '刷新  F5', refresh, small: true),
          tiny,
          Expanded(
            child: Container(
              height: 36,
              decoration: box(r: 8, color: canvasTone),
              child: fileBreadcrumbs(),
            ),
          ),
          tiny,
        ],
        if (!narrow)
          SizedBox(
            width: (width * .28).clamp(130.0, 220.0),
            child: searchBox('搜索当前文件夹'),
          )
        else if (expanded) ...[
          Expanded(child: searchBox('搜索当前文件夹')),
          iconBtn(I.chevronRight, '返回路径栏', () {
            searchFocus.unfocus();
            search.clear();
            updateUI(() {
              query = '';
              _expandSearch = false;
            });
          }, small: true),
        ] else
          iconBtn(I.search, '搜索当前文件夹', _focusPaneSearch, small: true),
      ],
    );
  }
}
