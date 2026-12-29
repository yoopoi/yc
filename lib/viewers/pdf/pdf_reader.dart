import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../ui/kit.dart' as ui;
import '../remote_progress.dart';

part 'outline.dart';

typedef _Json = Map<String, dynamic>;
typedef _Raster = ({ImageProvider image, double aspect});
typedef PdfCall =
    Future<Map<String, dynamic>> Function(String, Map<String, dynamic>);

/// Only the engine can turn this scoped preview URL into a PDF session.
class PdfReader extends StatelessWidget {
  const PdfReader({
    super.key,
    required this.url,
    required this.call,
    this.remote = false,
  });
  final bool remote;
  final String url;
  final PdfCall call;

  @override
  Widget build(BuildContext context) =>
      _Document(key: ValueKey(url), url: url, call: call, remote: remote);
}

class _Document extends StatefulWidget {
  const _Document({
    super.key,
    required this.url,
    required this.call,
    required this.remote,
  });
  final bool remote;
  final String url;
  final PdfCall call;

  @override
  State<_Document> createState() => _DocumentState();
}

class _DocumentState extends State<_Document> {
  static int _serial = 0;
  final _transform = TransformationController();
  final _canvas = GlobalKey();
  String? _request, _session, _error;
  int _pages = 0, _page = 0, _baseWidth = 900, _renderedWidth = 0;
  _Raster? _sheet;
  bool _outlineOpen = true;
  final _thumbnails = <int, _Raster?>{};
  final _thumbnailQueue = <int>[];
  Timer? _refine;
  bool _rendering = false;
  ({int page, int width})? _pending;
  Offset? _tap, _swipe;
  double get _scale => _transform.value.getMaxScaleOnAxis();

  @override
  void initState() {
    super.initState();
    _transform.addListener(_scheduleRefinement);
    _open();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final pixels =
        MediaQuery.sizeOf(context).width *
        MediaQuery.devicePixelRatioOf(context);
    _baseWidth = pixels.ceil().clamp(900, 1680);
    _scheduleRefinement();
  }

  Future<void> _close(PdfCall call, _Json args) async {
    try {
      await call('pdfClose', args);
    } catch (_) {
      // The engine may already have disposed the session during shutdown.
    }
  }

  @override
  void dispose() {
    _refine?.cancel();
    _transform.dispose();
    _sheet?.image.evict();
    for (final thumb in _thumbnails.values) {
      thumb?.image.evict();
    }
    if (_session != null) {
      unawaited(_close(widget.call, {'session': _session}));
    } else if (_request != null) {
      unawaited(_close(widget.call, {'request': _request}));
    }
    super.dispose();
  }

  Future<void> _open() async {
    final call = widget.call;
    _request = '${DateTime.now().microsecondsSinceEpoch}-${++_serial}';
    try {
      final result = await call('pdfOpen', {
        'url': widget.url,
        'request': _request,
      });
      final session = result['session'] as String;
      if (!mounted) {
        await _close(call, {'session': session});
        return;
      }
      final count = result['pages'];
      if (count is! int || count < 1) {
        await _close(call, {'session': session});
        throw const FormatException('PDF 中没有可显示的页面');
      }
      setState(() {
        _session = session;
        _pages = count;
      });
      _enqueue(_baseWidth);
    } catch (e) {
      if (mounted) {
        setState(
          () =>
              _error = e is FormatException ? e.message : '无法打开 PDF，请检查文件和设备连接',
        );
      }
    } finally {
      _request = null;
    }
  }

  // A single native render at a time. Rapid navigation replaces the previous
  // target and takes precedence over any thumbnails still waiting.
  void _enqueue(int width) {
    _pending = (page: _page, width: width);
    if (!_rendering) unawaited(_drain());
  }

  void _requestThumbnails(List<int> window) {
    _thumbnailQueue.clear();
    for (final page in window) {
      // The selected thumbnail reuses the open sheet instead of re-rendering.
      if (page == _page) continue;
      if (_thumbnails.containsKey(page)) {
        _thumbnails[page] = _thumbnails.remove(page);
      } else {
        _thumbnailQueue.add(page);
      }
    }
    if (!_rendering && _thumbnailQueue.isNotEmpty) unawaited(_drain());
  }

  Future<_Raster> _render(int page, int width, {bool thumbnail = false}) async {
    final result = await widget.call('pdfPage', {
      'session': _session,
      'page': page,
      'width': width,
    });
    final data = result['bytes'];
    final bytes = data is String ? base64Decode(data) : data as Uint8List;
    final w = result['width'] as int, h = result['height'] as int;
    if (bytes.isEmpty || w <= 0 || h <= 0) {
      throw const FormatException('PDF 页面数据无效');
    }
    final ImageProvider image = MemoryImage(bytes);
    return (
      image: thumbnail
          ? ResizeImage(
              image,
              width: 240,
              height: 360,
              policy: ResizeImagePolicy.fit,
            )
          : image,
      aspect: w / h,
    );
  }

  Future<void> _renderThumbnail() async {
    final page = _thumbnailQueue.first;
    _Raster? thumb;
    try {
      thumb = await _render(page, 240, thumbnail: true);
    } catch (_) {
      // A damaged thumbnail should never interrupt the main reader.
    }
    if (!mounted || !_thumbnailQueue.remove(page)) return;
    setState(() {
      _thumbnails[page] = thumb;
      if (_thumbnails.length > 24) {
        _thumbnails.remove(_thumbnails.keys.first)?.image.evict();
      }
    });
  }

  Future<void> _drain() async {
    _rendering = true;
    try {
      while (mounted) {
        final target = _pending;
        if (target == null) {
          if (_thumbnailQueue.isEmpty) break;
          await _renderThumbnail();
          continue;
        }
        _pending = null;
        try {
          final sheet = await _render(target.page, target.width);
          if (!mounted || _pending != null) continue;
          _sheet?.image.evict();
          setState(() {
            _sheet = sheet;
            _renderedWidth = target.width;
          });
        } catch (e) {
          if (!mounted || _pending != null || _sheet != null) continue;
          setState(
            () => _error = e is FormatException
                ? e.message
                : '无法显示第 ${target.page + 1} 页，请检查 PDF 文件',
          );
        }
      }
    } finally {
      _rendering = false;
    }
  }

  // Keep panning responsive. Only ask for a sharper page once zoom settles.
  void _scheduleRefinement() {
    _refine?.cancel();
    if (_sheet == null || _renderedWidth >= 3000) return;
    final width = (_baseWidth * _scale).ceil().clamp(240, 3000);
    if (width <= _renderedWidth * 1.15) return;
    _refine = Timer(const Duration(milliseconds: 260), () {
      if (width > _renderedWidth) _enqueue(width);
    });
  }

  void _go(int index, {bool retry = false}) {
    if (index < 0 || index >= _pages || (index == _page && !retry)) return;
    _refine?.cancel();
    _sheet?.image.evict();
    _thumbnailQueue.clear();
    setState(() {
      _sheet = null;
      if (_thumbnails[index] == null) _thumbnails.remove(index);
      _error = null;
      _page = index;
      _transform.value = Matrix4.identity();
    });
    _enqueue(_baseWidth);
  }

  void _zoom(double requested, [Offset? point]) {
    final size = _canvas.currentContext?.size;
    if (size == null) return;
    final zoom = requested.clamp(1.0, 6.0);
    final focal = point ?? size.center(Offset.zero);
    final delta = focal - _transform.toScene(focal) * zoom;
    _transform.value = Matrix4.identity()
      ..translateByDouble(
        delta.dx.clamp((1 - zoom) * size.width, 0.0),
        delta.dy.clamp((1 - zoom) * size.height, 0.0),
        0,
        1,
      )
      ..scaleByDouble(zoom, zoom, 1, 1);
  }

  Future<void> _jump() async {
    if (_pages < 2) return;
    final page = await showCupertinoDialog<int>(
      context: context,
      barrierDismissible: true,
      builder: (_) => _JumpToPage(_page + 1, _pages),
    );
    if (mounted && page != null) _go(page - 1);
  }

  Widget _toolbar(double available) {
    final small = available < 390;
    Widget icon(IconData icon, String name, VoidCallback? action) =>
        ui.iconBtn(icon, name, action, small: small);
    return ColoredBox(
      color: ui.sheetTone,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            ui.iconBtn(
              _outlineOpen
                  ? LucideIcons.panelLeftClose
                  : LucideIcons.panelLeftOpen,
              _outlineOpen ? '收起页面大纲' : '展开页面大纲',
              () => setState(() {
                _outlineOpen = !_outlineOpen;
                _thumbnailQueue.clear();
              }),
              small: small,
              c: _outlineOpen ? ui.blue : ui.sub,
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                icon(
                  LucideIcons.chevronLeft,
                  '上一页',
                  _page > 0 ? () => _go(_page - 1) : null,
                ),
                ui.Hit(
                  Container(
                    constraints: const BoxConstraints(
                      maxWidth: 118,
                      minWidth: 65,
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                    decoration: ui.box(
                      color: ui.pale,
                      r: 8,
                      border: ui.paperMode,
                    ),
                    child: Center(
                      widthFactor: 1,
                      child: ui.txt(
                        '${_page + 1} / $_pages',
                        c: ui.blue,
                        bold: true,
                      ),
                    ),
                  ),
                  _pages > 1 ? _jump : null,
                  hint: '跳转到页码',
                ),
                icon(
                  LucideIcons.chevronRight,
                  '下一页',
                  _page + 1 < _pages ? () => _go(_page + 1) : null,
                ),
              ],
            ),
            ValueListenableBuilder(
              valueListenable: _transform,
              builder: (_, matrix, _) {
                final scale = matrix.getMaxScaleOnAxis();
                return Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    icon(
                      LucideIcons.zoomOut,
                      '缩小',
                      scale > 1 ? () => _zoom(scale / 1.5) : null,
                    ),
                    ui.Hit(
                      SizedBox(
                        width: 58,
                        height: 36,
                        child: Center(
                          child: ui.txt(
                            '${(scale * 100).round()}%',
                            c: ui.blue,
                          ),
                        ),
                      ),
                      () => _zoom(1),
                      hint: '适应窗口',
                    ),
                    icon(
                      LucideIcons.zoomIn,
                      '放大',
                      _sheet != null && scale < 6
                          ? () => _zoom(scale * 1.5)
                          : null,
                    ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _message(String text, {bool retry = false}) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(18),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (retry || ui.reduceMotion)
            Icon(LucideIcons.fileText, size: 32, color: ui.sub)
          else
            CupertinoActivityIndicator(color: ui.blue),
          ui.gap,
          Text(text, textAlign: TextAlign.center, style: ui.style(14, ui.sub)),
          if (retry) ...[
            ui.space,
            ui.button(LucideIcons.refreshCw, '重试', () {
              if (_session == null) {
                if (_request != null) return;
                setState(() => _error = null);
                _open();
              } else {
                _go(_page, retry: true);
              }
            }, compact: true),
          ],
        ],
      ),
    ),
  );

  Widget _content() {
    if (_error != null) return _message(_error!, retry: true);
    if (_sheet == null) {
      final status = _message(
        _session == null ? '正在打开 PDF…' : '正在载入第 ${_page + 1} 页…',
      );
      final request = _request;
      if (!widget.remote || request == null || _session != null) return status;
      return RemoteProgress(
        request: request,
        call: widget.call,
        color: ui.sub,
        child: status,
      );
    }
    return GestureDetector(
      key: _canvas,
      onDoubleTapDown: (e) => _tap = e.localPosition,
      onDoubleTap: () => _zoom(_scale > 1.01 ? 1 : 2, _tap),
      child: InteractiveViewer(
        transformationController: _transform,
        maxScale: 6,
        minScale: 1,
        trackpadScrollCausesScale: true,
        onInteractionStart: (e) {
          _swipe = e.pointerCount == 1 && _scale <= 1.01
              ? e.localFocalPoint
              : null;
        },
        onInteractionUpdate: (e) {
          if (e.pointerCount != 1 || _scale > 1.01) _swipe = null;
          if (_swipe == null) return;
          final distance = e.localFocalPoint - _swipe!;
          if (distance.dx.abs() > 65 &&
              distance.dx.abs() > distance.dy.abs() * 1.5) {
            _swipe = null;
            _go(_page + (distance.dx < 0 ? 1 : -1));
          }
        },
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Center(
            child: AspectRatio(
              aspectRatio: _sheet!.aspect,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: const Color(0xffffffff),
                  boxShadow: ui.paperMode
                      ? null
                      : const [
                          BoxShadow(
                            color: Color(0x22000000),
                            blurRadius: 12,
                            offset: Offset(0, 3),
                          ),
                        ],
                ),
                child: Image(
                  image: _sheet!.image,
                  gaplessPlayback: true,
                  semanticLabel: 'PDF 第 ${_page + 1} 页，共 $_pages 页',
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) => ColoredBox(
                    color: ui.sheetTone,
                    child: _message('无法解码 PDF 页面', retry: true),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    MediaQuery.platformBrightnessOf(context);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
            _go(_page - 1),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
            _go(_page + 1),
        const SingleActivator(LogicalKeyboardKey.arrowUp): () => _go(_page - 1),
        const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
            _go(_page + 1),
        const SingleActivator(LogicalKeyboardKey.pageUp): () => _go(_page - 1),
        const SingleActivator(LogicalKeyboardKey.pageDown): () =>
            _go(_page + 1),
        const SingleActivator(LogicalKeyboardKey.home): () => _go(0),
        const SingleActivator(LogicalKeyboardKey.end): () => _go(_pages - 1),
        const SingleActivator(LogicalKeyboardKey.keyG, control: true): _jump,
        const SingleActivator(LogicalKeyboardKey.equal): () =>
            _zoom(_scale * 1.5),
        const SingleActivator(LogicalKeyboardKey.minus): () =>
            _zoom(_scale / 1.5),
        const SingleActivator(LogicalKeyboardKey.digit0): () => _zoom(1),
      },
      child: Focus(
        autofocus: true,
        child: LayoutBuilder(
          builder: (_, bounds) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_outlineOpen && _pages != 0)
                      _PageOutline(
                        width: bounds.maxWidth >= 600
                            ? (bounds.maxWidth * .16).clamp(120, 178)
                            : (bounds.maxWidth * .18).clamp(58, 88),
                        count: _pages,
                        page: _page,
                        sheet: _sheet,
                        thumbnails: _thumbnails,
                        request: _requestThumbnails,
                        select: (index) => _go(index, retry: _error != null),
                      ),
                    Expanded(
                      child: ColoredBox(
                        color: ui.paperMode
                            ? ui.white
                            : ui.adaptive(0xffedf2f9, 0xff0a0e16),
                        child: _content(),
                      ),
                    ),
                  ],
                ),
              ),
              if (_pages != 0) ...[ui.line, _toolbar(bounds.maxWidth)],
            ],
          ),
        ),
      ),
    );
  }
}

class _JumpToPage extends StatefulWidget {
  const _JumpToPage(this.current, this.total);
  final int current, total;

  @override
  State<_JumpToPage> createState() => _JumpToPageState();
}

class _JumpToPageState extends State<_JumpToPage> {
  late final _number = TextEditingController(text: widget.current.toString());
  bool _invalid = false;

  @override
  void initState() {
    super.initState();
    _number.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _number.text.length,
    );
  }

  @override
  void dispose() {
    _number.dispose();
    super.dispose();
  }

  void _submit() {
    final value = int.tryParse(_number.text);
    if (value == null || value < 1 || value > widget.total) {
      setState(() => _invalid = true);
      return;
    }
    Navigator.pop(context, value);
  }

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        18,
        18,
        18,
        MediaQuery.viewInsetsOf(context).bottom + 18,
      ),
      child: Container(
        width: 300,
        decoration: ui.box(color: ui.sheetTone),
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ui.section('跳转到页码'),
            ui.gap,
            CupertinoTextField(
              controller: _number,
              autofocus: true,
              keyboardType: TextInputType.number,
              textInputAction: TextInputAction.done,
              style: ui.style(16),
              padding: const EdgeInsets.all(10),
              decoration: ui.box(color: ui.mist, r: 8),
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              onSubmitted: (_) => _submit(),
              onChanged: (_) {
                if (_invalid) setState(() => _invalid = false);
              },
            ),
            ui.tiny,
            ui.txt(
              '请输入 1 至 ${widget.total} 的页码',
              c: _invalid ? ui.red : ui.sub,
              size: 13,
            ),
            ui.space,
            Row(
              children: [
                Expanded(
                  child: ui.button(
                    LucideIcons.x,
                    '取消',
                    () => Navigator.pop(context),
                  ),
                ),
                ui.gap,
                Expanded(
                  child: ui.button(
                    LucideIcons.arrowRight,
                    '跳转',
                    _submit,
                    primary: true,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
