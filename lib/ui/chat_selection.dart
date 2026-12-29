part of '../main.dart';

const _maxChatSelection = 100;

String _selectionSummary(List<J> rows) {
  final files = rows.where((m) => m['kind'] == 'file').length;
  return '${rows.length} 条消息${files == 0 ? '' : '，含 $files 个文件'}';
}

extension _ChatSelection on _ConversationState {
  // Store IDs only. New messages, pagination and progress refreshes can all
  // move rows while the selection is active.
  List<J> get _selectedRows => [
    for (final row in _messages)
      if (_selectedIds.contains(row['id'])) row,
  ];

  void _beginSelection(J m) {
    if (_selectionBusy) return;
    _showEmoji(false);
    _focus.unfocus();
    host._cancelMessageSelection = _exitSelection;
    _changeSelection(() {
      _selecting = true;
      _selectedIds
        ..clear()
        ..add(m['id']);
    });
  }

  void _clearSelection() {
    _selecting = false;
    _selectedIds.clear();
    if (host._cancelMessageSelection == _exitSelection) {
      host._cancelMessageSelection = null;
    }
  }

  void _endSelection() {
    if (mounted && !_selectionBusy) _changeSelection(_clearSelection);
  }

  void _toggleMessage(String id) {
    if (_selectionBusy) return;
    if (!_selectedIds.contains(id) &&
        _selectedIds.length >= _maxChatSelection) {
      host.info('一次最多选择 $_maxChatSelection 条消息');
      return;
    }
    _changeSelection(() {
      if (!_selectedIds.remove(id)) _selectedIds.add(id);
    });
  }

  Widget _selectionHeader(bool compact) {
    final n = _selectedIds.length;
    final all = n == _messages.length || n == _maxChatSelection;
    final limited = _messages.length > _maxChatSelection;
    return ColoredBox(
      color: sheetTone,
      child: Padding(
        padding: EdgeInsets.symmetric(vertical: compact ? 0 : 6, horizontal: 6),
        child: Row(
          children: [
            iconBtn(I.x, '取消多选', _selectionBusy ? null : _endSelection),
            gap,
            Expanded(
              child: txt(n == 0 ? '选择消息' : '已选 $n 条', bold: true, size: 16),
            ),
            iconBtn(
              all ? I.squareMinus : I.listChecks,
              all
                  ? '清空选择'
                  : limited
                  ? '补选至 100 条，优先最近消息'
                  : '全选已加载的消息',
              _selectionBusy
                  ? null
                  : () => _changeSelection(() {
                      if (all) {
                        _selectedIds.clear();
                      } else {
                        for (final m in _messages.reversed) {
                          if (_selectedIds.length == _maxChatSelection) break;
                          _selectedIds.add(m['id']);
                        }
                      }
                    }),
              c: blue,
            ),
          ],
        ),
      ),
    );
  }

  Widget _selectionRow(J m, Widget content) {
    final String id = m['id'];
    final checked = _selectedIds.contains(id);
    final row = Semantics(
      key: ValueKey('select-message-$id'),
      checked: checked,
      child: Hit(
        Container(
          padding: const EdgeInsets.symmetric(vertical: 4),
          decoration: BoxDecoration(
            color: checked && !paperMode ? blue.withValues(alpha: .10) : null,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            children: [
              SizedBox(
                width: 40,
                height: 44,
                child: Icon(
                  checked ? I.circleCheck : I.circle,
                  color: paperMode
                      ? ink
                      : checked
                      ? blue
                      : sub,
                  size: 22,
                ),
              ),
              Expanded(
                child: ExcludeFocus(child: IgnorePointer(child: content)),
              ),
            ],
          ),
        ),
        _selectionBusy ? null : () => _toggleMessage(id),
        hint: checked ? '取消选择消息' : '选择消息',
      ),
    );
    return checked && !_selectionBusy ? _draggableMessage(m, row) : row;
  }

  Future<void> _useSelection(Future<void> Function() run) async {
    if (!_selecting || _selectionBusy || _selectedIds.isEmpty) return;
    _changeSelection(() => _selectionBusy = true);
    try {
      await run();
    } finally {
      if (mounted) _changeSelection(() => _selectionBusy = false);
    }
  }

  Widget _selectionActions(double width) {
    final rows = _selectedRows;
    final one = rows.length == 1 ? rows.single : null;
    final ready = rows.isNotEmpty && rows.every(_available);
    final exportable = _dragOut && rows.isNotEmpty && rows.every(_canDragOut);
    final note = rows.isEmpty
        ? '点按消息进行选择'
        : !ready
        ? '含暂不可转发的消息'
        : exportable
        ? '拖出窗口即可复制文件'
        : _selectionSummary(rows);
    final quick = (!_desktop || !widget.split) && one != null && width >= 300;
    Widget action(IconData icon, String label, VoidCallback? tap, Color color) {
      // Keep quick actions discoverable on a phone after a long press.
      if (quick) {
        return Hit(
          SizedBox(
            height: 52,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 18, color: tap == null ? sub : color),
                tiny,
                Flexible(
                  child: txt(label, size: 13, c: tap == null ? sub : color),
                ),
              ],
            ),
          ),
          tap,
        );
      }
      return iconBtn(icon, label, tap, c: color);
    }

    Widget slot(Widget child) => quick ? Expanded(child: child) : child;
    return ColoredBox(
      color: sheetTone,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          line,
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 8),
            child: Row(
              children: [
                if (!quick)
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(left: 8),
                      child: txt(note, size: 12, c: sub, lines: 2),
                    ),
                  ),
                if (_selectionBusy)
                  Expanded(
                    child: Center(child: txt('正在处理…', c: sub, size: 13)),
                  )
                else ...[
                  if (one != null)
                    slot(
                      action(
                        I.star,
                        one['favorite'] == true ? '取消收藏' : '收藏',
                        () async {
                          _endSelection();
                          await _favorite(one);
                        },
                        blue,
                      ),
                    ),
                  if (one != null &&
                      _canDragOut(one) &&
                      host.me['platform'] == 'Android')
                    slot(
                      action(I.share, '保存/分享', () {
                        _endSelection();
                        host._exportOptions(one);
                      }, blue),
                    ),
                  if (one != null && one['kind'] == 'text')
                    slot(
                      action(I.copy, '复制消息', () {
                        _endSelection();
                        _copy(one['text']);
                      }, ink),
                    ),
                  if (one != null &&
                      one['kind'] == 'text' &&
                      one['mine'] == true &&
                      one['state'] == 'error')
                    iconBtn(
                      I.refreshCw,
                      '重试发送',
                      () {
                        _endSelection();
                        _retry(one);
                      },
                      small: true,
                      c: blue,
                    ),
                  slot(
                    action(
                      I.forward,
                      one == null ? '批量转发' : '转发',
                      ready
                          ? () => _useSelection(() => _forwardRows(rows))
                          : null,
                      blue,
                    ),
                  ),
                  slot(
                    action(
                      I.trash2,
                      one == null ? '批量删除' : '删除',
                      rows.isNotEmpty
                          ? () => _useSelection(() async {
                              await _deleteRows(rows);
                            })
                          : null,
                      red,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
