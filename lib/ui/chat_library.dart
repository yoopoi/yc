part of '../main.dart';

/// The same history query powers a full-page search and the file panel inside
/// a conversation. Opening a search hit always returns to its original thread.
class _ChatLibrary extends StatefulWidget {
  const _ChatLibrary({
    required this.host,
    required this.close,
    required this.locate,
    this.peer,
    this.initialQuery = '',
    this.open,
    this.wrapDrag,
    this.forward,
    this.remove,
    this.menu,
  });

  final _Workspace host;
  final VoidCallback close;
  final ValueChanged<J> locate;
  final String? peer;
  final String initialQuery;
  final Future<void> Function(J)? open;
  final Widget Function(J, Widget, List<J>)? wrapDrag;
  final Future<void> Function(List<J>)? forward;
  final Future<bool> Function(List<J>)? remove;
  final Future<void> Function(J, Offset)? menu;

  @override
  State<_ChatLibrary> createState() => _ChatLibraryState();
}

const _historyKinds = {
  'all': '全部',
  'files': '全部文件',
  'image': '图片',
  'video': '视频',
  'document': '文档',
  'archive': '压缩包',
  'code': '代码',
  'links': '链接',
  'favorites': '收藏',
};
const _libraryKinds = {
  'all': '全部',
  'files': '全部文件',
  'media': '图片与视频',
  'document': '文档',
  'recent': '最近使用',
  'favorites': '收藏',
  'links': '链接',
};

typedef _HistoryDates = ({DateTime start, DateTime end});

String _historyDate(DateTime d) =>
    '${d.year}/${d.month.toString().padLeft(2, '0')}/${d.day.toString().padLeft(2, '0')}';

class _ChatLibraryState extends State<_ChatLibrary> {
  _Workspace get host => widget.host;
  bool get _global => widget.peer == null;
  late final _text = TextEditingController(text: widget.initialQuery);
  final _focus = FocusNode();
  final _scroll = ScrollController();
  String _category = 'all';
  late String _committed = widget.initialQuery;
  String? _device;
  _HistoryDates? _dates;
  bool _grid = false;
  Timer? _debounce;
  String? _cursor, _error;
  var _request = 0;
  bool _loading = true;
  final _items = <J>[];
  final _favoriteBusy = <(String, String)>{};
  final _selected = <String>{};
  bool _selecting = false, _busy = false;
  VoidCallback? _previousBack;

  @override
  void initState() {
    super.initState();
    _text.addListener(() {
      if (_composing(_text) || _text.text == _committed) return;
      _change(() => _committed = _text.text, typing: true);
    });
    if (!_global) {
      _previousBack = host._cancelMessageSelection;
      host._cancelMessageSelection = _back;
    }
    _load();
  }

  @override
  void dispose() {
    if (host._cancelMessageSelection == _back) {
      host._cancelMessageSelection = _previousBack;
    }
    _debounce?.cancel();
    _scroll.dispose();
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _back() {
    if (_busy || _composing(_text)) return;
    if (_selecting) {
      setState(_endSelection);
    } else {
      widget.close();
    }
  }

  void _change(VoidCallback apply, {bool typing = false}) {
    _debounce?.cancel();
    // Invalidate the previous request immediately, including during debounce.
    _request++;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() {
      apply();
      _items.clear();
      _cursor = _error = null;
      _loading = true;
    });
    if (typing && _committed.isNotEmpty) {
      _debounce = Timer(const Duration(milliseconds: 210), _load);
    } else {
      _load();
    }
  }

  Future<void> _load({bool more = false, bool refresh = false}) async {
    _debounce?.cancel();
    final token = ++_request;
    if (!_loading) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    final range = _dates;
    final query = _committed.trim();
    final filter = <String, dynamic>{
      'device': ?(widget.peer ?? _device),
      if (query.isNotEmpty) 'query': query,
      'category': _category,
      if (range != null) ...{
        'from': range.start.millisecondsSinceEpoch,
        'until': DateTime(
          range.end.year,
          range.end.month,
          range.end.day + 1,
        ).millisecondsSinceEpoch,
      },
      'limit': 40,
    };
    try {
      String? cursor = more ? _cursor : null;
      final rows = <J>[];
      // Menus can remove the selected row or toggle a favorite. Reconcile
      // the loaded pages without jumping back to the beginning of the list.
      do {
        final result = await host.widget.call('chatSearch', {
          ...filter,
          'cursor': ?cursor,
        });
        if (!mounted || token != _request) return;
        final page = List<J>.from(result['messages'] ?? const []);
        rows.addAll(page);
        final next = result['cursor'] as String?;
        cursor = next == cursor || page.isEmpty ? null : next;
      } while (refresh && cursor != null && rows.length < _items.length);
      setState(() {
        if (!more) _items.clear();
        final seen = {for (final row in _items) (row['peer'], row['id'])};
        _items.addAll(rows.where((m) => seen.add((m['peer'], m['id']))));
        _cursor = cursor;
        _loading = false;
      });
    } catch (error) {
      if (mounted && token == _request) {
        setState(() {
          _error = errorText(error);
          _loading = false;
        });
      }
    }
  }

  void _endSelection() {
    _selected.clear();
    _selecting = false;
  }

  void _toggle(J row) {
    if (_busy) return;
    _focus.unfocus();
    final String id = row['id'];
    if (!_selected.contains(id) && _selected.length >= _maxChatSelection) {
      host.info('一次最多选择 $_maxChatSelection 条消息');
      return;
    }
    setState(() {
      _selecting = true;
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  List<J> get _selection {
    final rows = _items.reversed
        .where((m) => _selected.contains(m['id']))
        .toList();
    if (rows.every((m) => m['seq'] is int)) {
      rows.sort((a, b) => (a['seq'] as int).compareTo(b['seq']));
    }
    return rows;
  }

  Future<void> _act(bool delete) async {
    if (_busy || _selected.isEmpty) return;
    final rows = _selection;
    setState(() => _busy = true);
    try {
      if (delete) {
        if (!await widget.remove!(rows) || !mounted) return;
        setState(() {
          _items.removeWhere((m) => _selected.contains(m['id']));
          _endSelection();
        });
        await _load(refresh: true);
      } else {
        await widget.forward!(rows);
        if (mounted) setState(_endSelection);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _favorite(J row) async {
    final String peer = row['peer'], id = row['id'];
    final key = (peer, id);
    if (!_favoriteBusy.add(key)) return;
    final value = row['favorite'] != true;
    try {
      await host.widget.call('chatFavorite', {
        'device': peer,
        'id': id,
        'value': value,
      });
      if (!mounted) return;
      setState(() {
        for (int i = 0; i < _items.length; i++) {
          final item = _items[i];
          if (item['id'] != id || item['peer'] != peer) continue;
          if (!value && _category == 'favorites') {
            _items.removeAt(i);
          } else {
            _items[i] = {...item, 'favorite': value};
          }
          break;
        }
      });
      if (_items.isEmpty && _cursor != null) await _load();
    } catch (error) {
      if (mounted) host.info(errorText(error));
    } finally {
      _favoriteBusy.remove(key);
    }
  }

  Future<void> _menu(J row, Offset position) async {
    if (_selecting || widget.menu == null) return;
    _focus.unfocus();
    final token = _request;
    await widget.menu!(row, position);
    if (mounted && token == _request) await _load(refresh: true);
  }

  Future<void> _open(J row) async {
    _focus.unfocus();
    if (_global) {
      widget.locate(row);
    } else if (row['kind'] == 'file') {
      await widget.open!(row);
      if (mounted && _category == 'recent') await _load(refresh: true);
    } else {
      final links = chatLinks(row['text']).map((l) => l.url).toSet();
      if (links.isEmpty) return widget.locate(row);
      final link = links.length == 1
          ? links.single
          : await host.popup<String>(
              '选择链接',
              (ctx, _) => Column(
                children: [
                  for (final url in links)
                    tile(
                      I.link2,
                      url,
                      null,
                      () => Navigator.pop(ctx, url),
                      titleLines: 3,
                    ),
                ],
              ),
            );
      if (link != null && mounted) {
        await host.run('openWebLink', {
          'url': link,
          'dark': darkMode,
          'eink': paperMode,
        });
      }
    }
  }

  Future<void> _pickDevice() async {
    _focus.unfocus();
    final selected = await host.popup<String>('选择设备', (ctx, _) {
      Widget entry(String id, String label, IconData icon) => tile(
        icon,
        label,
        null,
        () => Navigator.pop(ctx, id),
        end: id == (_device ?? '')
            ? Icon(I.check, size: 18, color: blue)
            : null,
      );
      return Column(
        children: [
          entry('', '全部设备', I.layers),
          for (final d in [host.me, ...host.pairedDevices])
            entry(
              d['id'],
              host._chatName(d['id']),
              isDesktopPlatform(d['platform']) ? I.monitor : I.smartphone,
            ),
        ],
      );
    });
    if (selected != null && mounted) {
      _change(() => _device = selected.isEmpty ? null : selected);
    }
  }

  Future<void> _pickDates() async {
    _focus.unfocus();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    DateTime? start = _dates?.start, end = _dates?.end;
    var month = DateTime((start ?? today).year, (start ?? today).month);
    // A second tap extends the range in either direction. A single tap is
    // already a valid single-day selection, even across a DST boundary.
    final choice = await host.popup<_HistoryDates>(
      '筛选日期',
      (ctx, update) {
        void step(int n) =>
            update(() => month = DateTime(month.year, month.month + n));
        final offset = month.weekday - 1;
        final last = DateTime(month.year, month.month + 1, 0).day;
        Widget day(int n) {
          if (n < 1 || n > last) return const Expanded(child: SizedBox());
          final d = DateTime(month.year, month.month, n);
          final endpoint = d == start || d == end;
          final inside =
              start != null &&
              end != null &&
              d.isAfter(start!) &&
              d.isBefore(end!);
          return Expanded(
            child: Hit(
              key: ValueKey('library-date-${_historyDate(d)}'),
              SizedBox(
                height: 38,
                child: DecoratedBox(
                  decoration: box(
                    color: endpoint
                        ? (paperMode ? ink : actionFill)
                        : inside
                        ? pale
                        : sheetTone,
                    r: 8,
                    border: paperMode && inside,
                  ),
                  child: Center(
                    child: txt(
                      '$n',
                      c: endpoint
                          ? onAccent
                          : d == today
                          ? blue
                          : ink,
                      bold: endpoint || inside || d == today,
                    ),
                  ),
                ),
              ),
              () => update(() {
                if (start == null || end != null) {
                  start = d;
                  end = null;
                } else if (d.isBefore(start!)) {
                  end = start;
                  start = d;
                } else {
                  end = d;
                }
              }),
              hint: _historyDate(d),
            ),
          );
        }

        return Column(
          children: [
            Row(
              children: [
                for (final days in [1, 7, 30])
                  Expanded(
                    child: Hit(
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 9),
                        child: Center(
                          child: txt(days == 1 ? '今天' : '近 $days 天', c: blue),
                        ),
                      ),
                      () => Navigator.pop(ctx, (
                        start: DateTime(
                          now.year,
                          now.month,
                          now.day - days + 1,
                        ),
                        end: today,
                      )),
                    ),
                  ),
              ],
            ),
            line,
            Row(
              children: [
                iconBtn(I.chevronsLeft, '上一年', () => step(-12), small: true),
                iconBtn(I.chevronLeft, '上个月', () => step(-1), small: true),
                Expanded(
                  child: Center(
                    child: txt('${month.year}年${month.month}月', bold: true),
                  ),
                ),
                iconBtn(I.chevronRight, '下个月', () => step(1), small: true),
                iconBtn(I.chevronsRight, '下一年', () => step(12), small: true),
              ],
            ),
            Row(
              children: [
                for (final label in '一二三四五六日'.split(''))
                  Expanded(
                    child: Center(child: txt(label, c: sub, size: 12)),
                  ),
              ],
            ),
            tiny,
            for (int i = 1 - offset; i <= last; i += 7)
              Row(children: [for (int j = i; j < i + 7; j++) day(j)]),
            gap,
            txt(
              start == null ? '选择一天，或依次选中起止日期' : _datesLabel(start!, end),
              c: sub,
              size: 13,
            ),
          ],
        );
      },
      footer: (ctx, _) => button(
        I.check,
        '应用日期',
        start == null
            ? null
            : () {
                Navigator.pop(ctx, (start: start!, end: end ?? start!));
              },
        primary: true,
      ),
    );
    if (choice != null && mounted) _change(() => _dates = choice);
  }

  String _datesLabel(DateTime start, DateTime? end) =>
      end == null || start == end
      ? _historyDate(start)
      : '${_historyDate(start)} – ${_historyDate(end)}';

  Widget _icon(
    String key,
    IconData icon,
    String label,
    VoidCallback? tap, {
    Color? color,
    bool small = false,
  }) => KeyedSubtree(
    key: ValueKey('library-$key'),
    child: iconBtn(icon, label, tap, c: color, small: small),
  );

  Widget _header(bool compact) {
    final count = _selected.length;
    final all = count == _items.length || count >= _maxChatSelection;
    final canForward =
        count > 0 &&
        _selection.every(
          (m) =>
              m['kind'] == 'text' && m['state'] != 'error' ||
              m['state'] == 'complete' ||
              m['mine'] == true &&
                  m['kind'] == 'file' &&
                  !const {
                    'error',
                    'cancelled',
                    'declined',
                  }.contains(m['state']),
        );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      child: Row(
        children: [
          _icon(
            'back',
            _selecting ? I.x : I.arrowLeft,
            _selecting ? '取消多选' : '返回聊天',
            _busy ? null : _back,
            small: compact,
          ),
          tiny,
          if (_selecting) ...[
            Expanded(
              child: txt(
                count == 0 ? '选择消息' : '已选 $count 条',
                bold: true,
                size: 16,
              ),
            ),
            _icon(
              'all',
              all ? I.squareMinus : I.listChecks,
              all
                  ? '清空选择'
                  : _items.length > _maxChatSelection
                  ? '补选至 100 条'
                  : '全选已加载的消息',
              _busy
                  ? null
                  : () => setState(() {
                      if (all) {
                        _selected.clear();
                      } else {
                        for (final row in _items) {
                          if (_selected.length >= _maxChatSelection) break;
                          _selected.add(row['id']);
                        }
                      }
                    }),
              small: compact,
            ),
            _icon(
              'forward',
              I.forward,
              count > 0 && !canForward ? '含暂不可转发的消息' : '批量转发',
              _busy || !canForward ? null : () => _act(false),
              color: blue,
              small: compact,
            ),
            _icon(
              'delete',
              I.trash2,
              '批量删除',
              _busy || count == 0 ? null : () => _act(true),
              color: red,
              small: compact,
            ),
          ] else ...[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  txt(_global ? '全局搜索' : '聊天记录', bold: true, size: 17),
                  if (!_global)
                    txt(host._chatName(widget.peer!), size: 12, c: sub),
                ],
              ),
            ),
            if (!_global) ...[
              _icon(
                'view',
                _grid ? I.list : I.layoutGrid,
                _grid ? '列表视图' : '缩略图视图',
                () => setState(() => _grid = !_grid),
                small: compact,
              ),
              _icon(
                'select',
                I.listChecks,
                '多选',
                _items.isEmpty
                    ? null
                    : () {
                        _focus.unfocus();
                        setState(() => _selecting = true);
                      },
                small: compact,
              ),
            ],
            _icon(
              'refresh',
              I.refreshCw,
              '刷新结果',
              _loading ? null : () => _load(refresh: true),
              small: compact,
            ),
          ],
        ],
      ),
    );
  }

  Widget _searchBar() {
    final types = _global ? _historyKinds : _libraryKinds;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        children: [
          Expanded(
            child: CupertinoTextField(
              key: const ValueKey('library-search'),
              controller: _text,
              focusNode: _focus,
              autofocus: _global,
              textInputAction: TextInputAction.search,
              keyboardType: TextInputType.text,
              onEditingComplete: () {
                if (_composing(_text)) return;
                _focus.unfocus();
                _load();
              },
              placeholder: _global || _category == 'all'
                  ? '搜索历史消息或文件名'
                  : '在${types[_category]}中搜索',
              placeholderStyle: style(13, sub),
              style: style(14),
              decoration: box(color: mist, r: 9, border: paperMode),
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 9),
              prefix: Padding(
                padding: const EdgeInsets.only(left: 12),
                child: Icon(I.search, size: 16, color: sub),
              ),
              suffix: _committed.isEmpty
                  ? null
                  : _icon('clear', I.x, '清空搜索', _text.clear, small: true),
            ),
          ),
          tiny,
          if (_global)
            _icon(
              'device',
              I.monitorSmartphone,
              '按设备筛选',
              _pickDevice,
              color: _device == null ? sub : blue,
              small: true,
            ),
          _icon(
            'dates',
            I.calendarDays,
            '按日期筛选',
            _pickDates,
            color: _dates == null ? sub : blue,
            small: true,
          ),
        ],
      ),
    );
  }

  Widget _filters() {
    final types = _global ? _historyKinds : _libraryKinds;
    Widget active(String label, String hint, VoidCallback clear) => Hit(
      Container(
        decoration: box(color: pale, r: 7, border: paperMode),
        constraints: const BoxConstraints(maxWidth: 255),
        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 9),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(child: txt(label, size: 13, c: blue)),
            tiny,
            Icon(I.x, color: blue, size: 14),
          ],
        ),
      ),
      clear,
      hint: hint,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 9),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_device != null || _dates != null) ...[
            tiny,
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                if (_device != null)
                  active(
                    host._chatName(_device!),
                    '取消设备筛选',
                    () => _change(() => _device = null),
                  ),
                if (_dates != null)
                  active(
                    _datesLabel(_dates!.start, _dates!.end),
                    '取消日期筛选',
                    () => _change(() => _dates = null),
                  ),
              ],
            ),
          ],
          tiny,
          Wrap(
            spacing: 3,
            runSpacing: 3,
            children: [
              for (final item in types.entries)
                Hit(
                  key: ValueKey('library-category-${item.key}'),
                  Container(
                    decoration: item.key == _category
                        ? box(
                            color: paperMode ? ink : pale,
                            r: 8,
                            border: false,
                          )
                        : null,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 7,
                    ),
                    child: txt(
                      item.value,
                      size: 13,
                      c: item.key == _category
                          ? (paperMode ? onAccent : blue)
                          : sub,
                      bold: item.key == _category,
                    ),
                  ),
                  () {
                    _focus.unfocus();
                    if (_category != item.key) {
                      _change(() => _category = item.key);
                    }
                  },
                  hint: item.value,
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// A matching phrase may be thousands of characters into a message.
  /// Show a bounded excerpt around it without splitting a UTF-16 surrogate.
  Widget _title(J row) {
    String source = row['kind'] == 'file' ? row['name'] : row['text'];
    final query = _committed.trim();
    if (_category == 'links' && query.isEmpty) {
      final first = chatLinks(source).firstOrNull;
      if (first != null) source = first.url;
    }
    final match = query.isEmpty
        ? null
        : RegExp(
            RegExp.escape(query),
            caseSensitive: false,
            unicode: true,
          ).firstMatch(source);
    if (match == null) {
      if (source.length > 256) {
        final split = (source.codeUnitAt(256) & 0xfc00) == 0xdc00;
        source = '${source.substring(0, split ? 255 : 256)}…';
      }
      return txt(
        source.replaceAll(RegExp(r'[\r\n]+'), ' '),
        lines: _grid ? 1 : 2,
        bold: row['kind'] == 'file',
      );
    }
    var offset = match.start > 10 ? match.start - 10 : 0;
    if (offset > 0 && (source.codeUnitAt(offset) & 0xfc00) == 0xdc00) offset--;
    var end = (match.end + 110).clamp(0, source.length);
    if (end < source.length && (source.codeUnitAt(end) & 0xfc00) == 0xdc00) {
      end--;
    }
    return Text.rich(
      TextSpan(
        style: style(14),
        children: [
          if (offset != 0) const TextSpan(text: '…'),
          TextSpan(
            text: source
                .substring(offset, match.start)
                .replaceAll(RegExp(r'[\r\n]+'), ' '),
          ),
          TextSpan(
            text: match[0],
            style: style(
              14,
              blue,
              FontWeight.w700,
            ).copyWith(backgroundColor: paperMode ? null : pale),
          ),
          TextSpan(
            text: source
                .substring(match.end, end)
                .replaceAll(RegExp(r'[\r\n]+'), ' '),
          ),
          if (end != source.length) const TextSpan(text: '…'),
        ],
      ),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
  }

  Widget _details(J row) {
    final date = _category == 'recent' ? row['lastUsed'] : row['at'];
    final text = [
      if (_global) host._chatName(row['peer']),
      if (!_global && row['kind'] == 'file') bytes(row['size']),
      when(date ?? row['at']),
    ].join('  ·  ');
    return txt(text, size: 12, c: sub, lines: _global ? 2 : 1);
  }

  Widget _thumb(J row, double size) {
    if (row['kind'] == 'file') {
      return _ChatThumb(host: host, row: row, size: size);
    }
    return Container(
      width: size,
      height: size,
      decoration: box(color: pale, r: 10, border: paperMode),
      child: Icon(
        _category == 'links' ? I.link2 : I.messageSquareText,
        size: size * .44,
        color: blue,
      ),
    );
  }

  Widget _rowActions(J row) {
    final favorite = row['favorite'] == true;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _icon(
          'favorite-${row['id']}',
          favorite ? CupertinoIcons.star_fill : I.star,
          favorite ? '取消收藏' : '收藏',
          () => _favorite(row),
          color: favorite ? blue : sub,
          small: true,
        ),
        _icon(
          'locate-${row['id']}',
          I.locateFixed,
          '定位到原消息',
          () => widget.locate(row),
          small: true,
        ),
        Builder(
          builder: (anchor) =>
              _icon('menu-${row['id']}', I.ellipsis, '消息操作', () {
                final box = anchor.findRenderObject() as RenderBox;
                _menu(row, box.localToGlobal(box.size.center(Offset.zero)));
              }, small: true),
        ),
      ],
    );
  }

  Widget _result(J row, double width, List<J> selection) {
    final checked = _selected.contains(row['id']);
    final check = Icon(
      checked ? I.circleCheck : I.circle,
      color: checked ? blue : sub,
      size: 22,
    );
    final right = _global
        ? Icon(I.chevronRight, size: 17, color: sub)
        : _selecting
        ? check
        : _rowActions(row);
    final tight = width < 360 && !_global && !_selecting;
    final item = _grid
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: LayoutBuilder(
                  builder: (_, bounds) =>
                      Center(child: _thumb(row, bounds.biggest.shortestSide)),
                ),
              ),
              tiny,
              _title(row),
              _details(row),
              SizedBox(height: 36, child: Center(child: right)),
            ],
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Row(
                children: [
                  _thumb(row, 46),
                  gap,
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [_title(row), tiny, _details(row)],
                    ),
                  ),
                  if (!tight) ...[tiny, right],
                ],
              ),
              if (tight) right,
            ],
          );
    final tile = Semantics(
      checked: _selecting ? checked : null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onLongPress: _global ? null : () => _toggle(row),
        onSecondaryTapUp: _global
            ? null
            : (event) => _menu(row, event.globalPosition),
        child: Hit(
          Container(
            padding: const EdgeInsets.all(9),
            decoration: box(
              color: checked ? pale : const Color(0x00000000),
              border: _grid || checked,
              r: 10,
            ),
            child: item,
          ),
          _busy
              ? null
              : _selecting
              ? () => _toggle(row)
              : () => _open(row),
          hint: _selecting
              ? (checked ? '取消选择' : '选择消息')
              : _global
              ? '查看原消息'
              : '打开',
        ),
      ),
    );
    final draggable =
        widget.wrapDrag != null && !_busy && (!_selecting || checked);
    return KeyedSubtree(
      key: ValueKey('library-result-${row['peer']}-${row['id']}'),
      child: draggable
          ? widget.wrapDrag!(row, tile, _selecting ? selection : [row])
          : tile,
    );
  }

  Widget _footer() {
    if (_loading) {
      return reduceMotion
          ? txt('正在加载…', c: sub)
          : const CupertinoActivityIndicator();
    }
    if (_error != null) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          txt(_error!, c: red, lines: 3),
          gap,
          button(
            I.refreshCw,
            '重试',
            () => _load(more: _cursor != null),
            compact: true,
          ),
        ],
      );
    }
    if (_cursor != null) {
      return button(
        I.chevronDown,
        '加载更多',
        () => _load(more: true),
        compact: true,
      );
    }
    final active =
        _committed.trim().isNotEmpty || _device != null || _dates != null;
    final hint = active
        ? '没有符合条件的消息'
        : switch (_category) {
            'recent' => '最近打开的附件会显示在这里',
            'favorites' => '收藏后的消息和文件会显示在这里',
            'links' => '还没有分享过链接',
            'all' => '暂无聊天记录',
            _ =>
              '暂无${_category == 'files' ? '文件' : (_historyKinds[_category] ?? _libraryKinds[_category])}',
          };
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(active ? I.searchX : I.folderOpen, color: sub, size: 32),
        gap,
        txt(hint, c: sub, lines: 2),
        if (active) ...[
          gap,
          button(
            I.x,
            '清空筛选',
            () => _change(() {
              _committed = '';
              _text.clear();
              _dates = null;
              _device = null;
              _category = 'all';
            }),
            compact: true,
          ),
        ],
      ],
    );
  }

  Widget _body(BuildContext context, BoxConstraints bounds) {
    final selected = _selection;
    final fixed =
        bounds.maxHeight >= 440 &&
        bounds.maxWidth >= 300 &&
        MediaQuery.textScalerOf(context).scale(14) < 19;
    final columns = ((bounds.maxWidth - 12) / 148).floor().clamp(1, 8);
    final extent = ((bounds.maxWidth - 12) / columns).clamp(120.0, 188.0);
    final cellHeight =
        extent + 52 + MediaQuery.textScalerOf(context).scale(52.0);
    return Column(
      children: [
        _header(bounds.maxWidth < 420 || bounds.maxHeight < 300),
        if (!_selecting) _searchBar(),
        if (!_selecting && fixed) _filters(),
        line,
        Expanded(
          child: CustomScrollView(
            key: const ValueKey('library-results'),
            controller: _scroll,
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            slivers: [
              if (!_selecting && !fixed) SliverToBoxAdapter(child: _filters()),
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
                sliver: _grid
                    ? SliverGrid.builder(
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: columns,
                          mainAxisExtent: cellHeight,
                          crossAxisSpacing: 8,
                          mainAxisSpacing: 8,
                        ),
                        itemCount: _items.length,
                        itemBuilder: (_, i) =>
                            _result(_items[i], extent, selected),
                      )
                    : SliverList.builder(
                        itemCount: _items.length,
                        itemBuilder: (_, i) =>
                            _result(_items[i], bounds.maxWidth, selected),
                      ),
              ),
              if (_items.isEmpty ||
                  _loading ||
                  _error != null ||
                  _cursor != null)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.symmetric(
                      vertical: _items.isEmpty ? 55 : 16,
                      horizontal: 15,
                    ),
                    child: Center(child: _footer()),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  void _focusSearch() {
    if (_selecting || _composing(_text)) return;
    _focus.requestFocus();
    _text.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _text.text.length,
    );
  }

  @override
  Widget build(BuildContext context) {
    MediaQuery.platformBrightnessOf(context);
    final panel = CallbackShortcuts(
      bindings: {
        if (_global) const SingleActivator(LogicalKeyboardKey.escape): _back,
        const SingleActivator(LogicalKeyboardKey.keyF, control: true):
            _focusSearch,
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true):
            _focusSearch,
        const SingleActivator(LogicalKeyboardKey.f5): () =>
            _load(refresh: true),
      },
      child: Focus(
        autofocus: !_global,
        child: ColoredBox(
          color: sheetTone,
          child: LayoutBuilder(builder: _body),
        ),
      ),
    );
    if (!_global) return panel;
    return CupertinoPageScaffold(
      backgroundColor: canvasTone,
      child: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 880),
            child: panel,
          ),
        ),
      ),
    );
  }
}
