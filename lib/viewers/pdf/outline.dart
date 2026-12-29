part of 'pdf_reader.dart';

/// Fixed slots keep long documents stable while differently shaped pages
/// arrive. Only the sheet inside each slot adopts the PDF page's aspect ratio.
class _PageOutline extends StatefulWidget {
  const _PageOutline({
    required this.width,
    required this.count,
    required this.page,
    required this.sheet,
    required this.thumbnails,
    required this.request,
    required this.select,
  });

  final double width;
  final int count, page;
  final _Raster? sheet;
  final Map<int, _Raster?> thumbnails;
  final ValueChanged<List<int>> request;
  final ValueChanged<int> select;

  @override
  State<_PageOutline> createState() => _PageOutlineState();
}

class _PageOutlineState extends State<_PageOutline> {
  final _scroll = ScrollController(keepScrollOffset: false);
  Timer? _settle;
  bool _following = false;
  double? _height;
  bool get _compact => widget.width < 100;
  double get _inset => _compact ? 9 : 18;
  double get _extent =>
      (widget.width - 2 * _inset) * 1.42 + (_compact ? 36 : 44);

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_scrolling);
  }

  @override
  void didUpdateWidget(_PageOutline oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.page != widget.page || oldWidget.width != widget.width) {
      _follow();
    }
  }

  @override
  void dispose() {
    _settle?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  void _follow() {
    if (_following) return;
    _following = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final position = _scroll.position;
      final top = _extent * widget.page;
      final view = position.viewportDimension;
      // Keep the strip still when the selected page is already fully visible.
      if (top < position.pixels || top + _extent > position.pixels + view) {
        _scroll.jumpTo(
          (top + (_extent - view) / 2).clamp(0.0, position.maxScrollExtent),
        );
      }
      _following = false;
      _settle?.cancel();
      _loadVisible();
    });
  }

  void _scrolling() {
    if (_following) return;
    // Replace pending previews immediately, without accumulating work during
    // a fling. Only the one native render already in flight may finish.
    widget.request(const []);
    _settle?.cancel();
    _settle = Timer(const Duration(milliseconds: 75), _loadVisible);
  }

  void _loadVisible() {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    if (position.viewportDimension <= 0) return;
    final first = math.max(0, (position.pixels / _extent).floor());
    final end = math.min(
      widget.count,
      ((position.pixels + position.viewportDimension) / _extent).ceil(),
    );
    final mid = (first + end - 1) / 2;
    final visible = [for (int i = first; i < end; i++) i]
      ..sort((a, b) => (a - mid).abs().compareTo((b - mid).abs()));
    if (!ui.reduceMotion) {
      if (first > 0) visible.add(first - 1);
      if (end < widget.count) visible.add(end);
    }
    widget.request(visible);
  }

  Widget _thumbnail(BuildContext context, int index) {
    final selected = index == widget.page;
    final thumb = (selected ? widget.sheet : null) ?? widget.thumbnails[index];
    final failed = thumb == null && widget.thumbnails.containsKey(index);
    final accent = ui.paperMode ? ui.ink : ui.actionFill;
    final edge = ui.paperMode ? ui.ink : ui.edge;
    final retry = Icon(LucideIcons.refreshCw, size: 16, color: ui.sub);
    return Semantics(
      selected: selected,
      child: ui.Hit(
        ExcludeSemantics(
          child: Padding(
            padding: EdgeInsets.fromLTRB(_inset, _compact ? 6 : 10, _inset, 5),
            child: Column(
              children: [
                Expanded(
                  child: Center(
                    child: AspectRatio(
                      aspectRatio: thumb?.aspect ?? 1 / 1.414,
                      child: Container(
                        decoration: BoxDecoration(
                          color: const Color(0xffffffff),
                          borderRadius: BorderRadius.circular(2),
                          border: Border.all(
                            color: selected ? accent : edge,
                            width: selected ? 2 : 1,
                          ),
                          boxShadow: ui.paperMode
                              ? null
                              : const [
                                  BoxShadow(
                                    color: Color(0x1c17263e),
                                    blurRadius: 4,
                                    offset: Offset(0, 1),
                                  ),
                                ],
                        ),
                        child: thumb != null
                            ? Image(
                                image: thumb.image,
                                fit: BoxFit.contain,
                                errorBuilder: (_, _, _) => retry,
                              )
                            : failed
                            ? retry
                            : const SizedBox.shrink(),
                      ),
                    ),
                  ),
                ),
                SizedBox(height: _compact ? 4 : 7),
                Container(
                  height: 20,
                  constraints: const BoxConstraints(minWidth: 27),
                  padding: const EdgeInsets.symmetric(horizontal: 5),
                  decoration: BoxDecoration(
                    color: selected ? accent : null,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Center(
                    widthFactor: 1,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: ui.txt(
                        '${index + 1}',
                        size: 12,
                        c: selected ? ui.onAccent : ui.sub,
                        bold: selected,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        () => widget.select(index),
        hint: '第 ${index + 1} 页',
        radius: 4,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: '页面大纲',
    container: true,
    child: Container(
      width: widget.width,
      decoration: BoxDecoration(
        color: ui.paperMode ? ui.white : ui.adaptive(0xffe4eaf2, 0xff141e2c),
        border: Border(
          right: BorderSide(color: ui.paperMode ? ui.ink : ui.edge),
        ),
      ),
      child: LayoutBuilder(
        builder: (_, bounds) {
          // ScrollMetricsNotification also fires while the user is browsing
          // other pages. Only an actual resize should re-anchor the outline.
          if (_height != bounds.maxHeight) {
            _height = bounds.maxHeight;
            _follow();
          }
          return ListView.builder(
            controller: _scroll,
            padding: EdgeInsets.zero,
            itemCount: widget.count,
            itemExtent: _extent,
            addAutomaticKeepAlives: false,
            itemBuilder: _thumbnail,
          );
        },
      ),
    ),
  );
}
