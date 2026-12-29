// Adapted from YiMap's lib/ui/review_cad_viewer.dart. Keep its model-space
// tile coordinates, gesture anchors and visible-grid cache on both platforms.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../ui/kit.dart' as kit;
import '../documents/documents.dart';
import '../remote_progress.dart';

const _background = Color(0xff192331);
const _foreground = Color(0xffe9eff7);
const _tilePixels = 256;
const _rootTile = (level: 0, x: 0, y: 0);
typedef _Tile = ({int level, int x, int y});

typedef _Json = Map<String, dynamic>;

class CadReader extends StatefulWidget {
  const CadReader({
    super.key,
    required this.url,
    required this.name,
    required this.size,
    required this.call,
    this.remote = false,
  });
  final bool remote;
  final String url, name;
  final int size;
  final Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)
  call;
  @override
  State<CadReader> createState() => _CadReaderState();
}

class _CadReaderState extends State<CadReader> {
  static int _sequence = 0;
  String? _request;
  String? _fallback;
  bool get _dxf => widget.name.toLowerCase().endsWith('.dxf');
  static const _requestLimit = 2;
  final _view = _DrawingView();
  final _inFlight = <_Tile>{};
  final _failed = <_Tile>{};
  int _generation = 0;
  bool _queued = false;
  bool _active = true;
  bool _hasImage = false;
  String? _documentId;
  String? _error;
  Offset? _gestureAnchor;
  double _gestureZoom = 1;
  Offset _doubleTapPosition = Offset.zero;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active = TickerMode.valuesOf(context).enabled;
    if (active == _active) return;
    _active = active;
    if (active) {
      _queueTiles();
    } else {
      _gestureAnchor = null;
      _view.pinching = false;
    }
  }

  @override
  void didUpdateWidget(CadReader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.url != oldWidget.url ||
        widget.name != oldWidget.name ||
        widget.size != oldWidget.size) {
      unawaited(_open());
    }
  }

  Future<void> _open() async {
    final generation = ++_generation;
    _releaseDrawing();
    _error = _fallback = null;
    _hasImage = false;
    final request = _request =
        'cad-${DateTime.now().microsecondsSinceEpoch}-${++_sequence}';
    try {
      final result = await widget.call('cadOpen', {
        'url': widget.url,
        'request': request,
      });
      final id = result['session'] as String;
      if (!mounted || generation != _generation) {
        await _close({'session': id});
        return;
      }
      _documentId = id;
      _view.reset(
        widthRatio: (result['widthRatio'] as num).toDouble(),
        heightRatio: (result['heightRatio'] as num).toDouble(),
        center: Offset(
          (result['centerX'] as num?)?.toDouble() ?? .5,
          (result['centerY'] as num?)?.toDouble() ?? .5,
        ),
      );

      setState(() {});
      _queueTiles();
    } catch (error) {
      if (!mounted || generation != _generation) return;
      final message = error is FormatException ? error.message : '无法打开图纸';
      if (_dxf || message.contains('不支持原生 CAD')) {
        _showFallback(message);
      } else {
        setState(() => _error = message);
      }
    } finally {
      if (_request == request) _request = null;
    }
  }

  Future<void> _close(_Json args) async {
    try {
      await widget.call('cadClose', args);
    } catch (_) {
      // The native host releases any remaining scene on shutdown.
    }
  }

  void _releaseDrawing() {
    final id = _documentId, request = _request;
    _documentId = _request = null;
    if (id != null) {
      unawaited(_close({'session': id}));
    } else if (request != null) {
      unawaited(_close({'request': request}));
    }
    _inFlight.clear();
    _failed.clear();
    _gestureAnchor = null;
    _view.clearImages();
  }

  void _showFallback(String reason) {
    ++_generation;
    _releaseDrawing();
    setState(() => _fallback = reason);
  }

  void _queueTiles() {
    if (!_active || _queued || _documentId == null) {
      return;
    }
    _queued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _queued = false;
      if (mounted) _loadVisibleTiles();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _loadVisibleTiles() {
    final id = _documentId;
    if (!_active || id == null || _view.viewport.isEmpty) {
      return;
    }
    final candidates = [_rootTile, ..._view.visible];
    for (final tile in candidates) {
      if (_inFlight.length >= _requestLimit) return;
      if (_view.useCachedImage(tile) ||
          _failed.contains(tile) ||
          !_inFlight.add(tile)) {
        continue;
      }
      unawaited(_loadTile(id, _generation, tile));
    }
    if (_inFlight.isEmpty) _view.finishLevel();
    if (!_hasImage &&
        _inFlight.isEmpty &&
        candidates.isNotEmpty &&
        candidates.every(_failed.contains)) {
      const message = '图纸渲染失败';
      if (_dxf) {
        _showFallback(message);
      } else if (_error != message) {
        setState(() => _error = message);
      }
    }
  }

  Future<void> _loadTile(String id, int generation, _Tile tile) async {
    bool current() => mounted && generation == _generation;
    try {
      final result = await widget.call('cadTile', {
        'session': id,
        'level': tile.level,
        'x': tile.x,
        'y': tile.y,
      });
      if (!current()) return;
      final data = result['bytes'];
      final bytes = data is String ? base64Decode(data) : data as Uint8List?;
      if (bytes == null || bytes.isEmpty) {
        throw const FormatException('CAD 瓦片为空');
      }
      final codec = await ui.instantiateImageCodec(bytes);
      try {
        final image = (await codec.getNextFrame()).image;
        if (!current()) {
          image.dispose();
          return;
        }
        _view.storeImage(tile, image);
        if (!_hasImage) setState(() => _hasImage = true);
      } finally {
        codec.dispose();
      }
    } catch (_) {
      if (current()) {
        if (_failed.length >= 160) _failed.remove(_failed.first);
        _failed.add(tile);
      }
    } finally {
      if (current()) {
        _inFlight.remove(tile);
        _queueTiles();
      }
    }
  }

  void _move(Offset point, Offset anchor, double zoom) {
    _view.move(point, anchor, zoom);
    _queueTiles();
  }

  void _zoomAt(Offset point, double factor) =>
      _move(point, _view.modelPoint(point), _view.zoom * factor);

  @override
  void dispose() {
    ++_generation;
    _releaseDrawing();
    _view.dispose();
    super.dispose();
  }

  Widget _retry() => kit.button(
    LucideIcons.refreshCw,
    '重新打开',
    () => setState(() => unawaited(_open())),
    compact: true,
  );

  Widget _loading() {
    final status = Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!kit.reduceMotion)
            const CupertinoActivityIndicator(color: _foreground),
          kit.gap,
          Text(
            _documentId == null ? '正在打开图纸' : '正在绘制图纸',
            style: kit.style(14, _foreground),
          ),
        ],
      ),
    );
    final request = _request;
    if (!widget.remote || request == null || _documentId != null) return status;
    return RemoteProgress(
      request: request,
      call: widget.call,
      color: _foreground,
      child: status,
    );
  }

  @override
  Widget build(BuildContext context) {
    MediaQuery.platformBrightnessOf(context);
    if (_fallback != null) {
      return Column(
        children: [
          ColoredBox(
            color: kit.mist,
            child: Row(
              children: [
                kit.tiny,
                Expanded(
                  child: kit.txt(
                    _dxf ? 'DXF · 二维图层模式' : 'DWG · 仅内嵌预览',
                    size: 13,
                    c: kit.sub,
                  ),
                ),
                kit.iconBtn(
                  LucideIcons.info,
                  '切换原因',
                  () => showCupertinoDialog<void>(
                    context: context,
                    builder: (context) => CupertinoAlertDialog(
                      title: const Text('图纸预览'),
                      content: Text(_fallback!),
                      actions: [
                        CupertinoDialogAction(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('关闭'),
                        ),
                      ],
                    ),
                  ),
                ),
                _retry(),
                kit.tiny,
              ],
            ),
          ),
          Expanded(
            child: DocumentView.remote(
              name: widget.name,
              url: widget.url,
              size: widget.size,
            ),
          ),
        ],
      );
    }
    final canvas = _canvas(context);
    if (!kit.paperMode) return canvas;
    return ColorFiltered(
      colorFilter: const ColorFilter.matrix([
        -.3,
        -.59,
        -.11,
        0,
        255,
        -.3,
        -.59,
        -.11,
        0,
        255,
        -.3,
        -.59,
        -.11,
        0,
        255,
        0,
        0,
        0,
        1,
        0,
      ]),
      child: canvas,
    );
  }

  Widget _canvas(BuildContext context) => ColoredBox(
    color: _background,
    child: LayoutBuilder(
      builder: (context, constraints) {
        if (!_active) return const SizedBox.shrink();
        final insets = MediaQuery.paddingOf(context);
        final resized = _view.resize(
          constraints.biggest,
          MediaQuery.devicePixelRatioOf(context).clamp(1.0, 2.0),
        );
        if (resized) _queueTiles();
        final canNavigate = _documentId != null && _error == null;
        return ClipRect(
          child: Stack(
            fit: StackFit.expand,
            children: [
              MouseRegion(
                cursor: canNavigate
                    ? SystemMouseCursors.grab
                    : SystemMouseCursors.basic,
                child: Listener(
                  onPointerSignal: (event) {
                    if (!canNavigate || event is! PointerScrollEvent) return;
                    GestureBinding.instance.pointerSignalResolver.register(
                      event,
                      (_) => _zoomAt(
                        event.localPosition,
                        math.exp(-event.scrollDelta.dy * .002),
                      ),
                    );
                  },
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onScaleStart: canNavigate
                        ? (event) {
                            _gestureAnchor = _view.modelPoint(
                              event.localFocalPoint,
                            );
                            _gestureZoom = _view.zoom;
                          }
                        : null,
                    onScaleUpdate: canNavigate
                        ? (event) {
                            if (_gestureAnchor case final anchor?) {
                              if (event.pointerCount > 1) _view.pinching = true;
                              _move(
                                event.localFocalPoint,
                                anchor,
                                _gestureZoom * event.scale,
                              );
                            }
                          }
                        : null,
                    onScaleEnd: (_) {
                      _gestureAnchor = null;
                      _view.pinching = false;
                      _queueTiles();
                    },
                    onDoubleTapDown: canNavigate
                        ? (event) => _doubleTapPosition = event.localPosition
                        : null,
                    onDoubleTap: canNavigate
                        ? () => _zoomAt(_doubleTapPosition, 2)
                        : null,
                    child: RepaintBoundary(
                      child: CustomPaint(painter: _DrawingPainter(_view)),
                    ),
                  ),
                ),
              ),

              if (_error case final message?)
                Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(20),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          message,
                          textAlign: TextAlign.center,
                          style: kit.style(14, _foreground),
                        ),
                        kit.gap,
                        _retry(),
                        kit.gap,
                        kit.button(
                          LucideIcons.image,
                          _dxf ? '切换到二维图层' : '查看内嵌预览',
                          () => _showFallback(message),
                        ),
                      ],
                    ),
                  ),
                )
              else if (!_hasImage)
                _loading(),
              if (canNavigate)
                Positioned(
                  right: 12 + insets.right,
                  bottom: 12 + insets.bottom,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: const Color(0xf02a394c),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_dxf)
                          kit.iconBtn(
                            LucideIcons.layers,
                            '切换到二维图层',
                            () => _showFallback(
                              '二维图层模式可单独筛选图层，仅支持部分二维图元。点「重新打开」返回完整图纸。',
                            ),
                            c: _foreground,
                          ),
                        kit.iconBtn(
                          LucideIcons.minus,
                          '缩小图纸',
                          () => _zoomAt(_view.screenCenter, 1 / 1.5),
                          c: _foreground,
                        ),
                        kit.iconBtn(
                          LucideIcons.plus,
                          '放大图纸',
                          () => _zoomAt(_view.screenCenter, 1.5),
                          c: _foreground,
                        ),
                        kit.iconBtn(LucideIcons.maximize, '适应图纸范围', () {
                          _view.fit();
                          _queueTiles();
                        }, c: _foreground),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    ),
  );
}

class _DrawingView extends ChangeNotifier {
  // A viewport must fit into the cache on its own, even at a tile boundary.
  // A tablet can otherwise evict the first visible tile before the last one
  // arrives and keep reloading the same tiles forever.
  static const _imageLimit = 72;
  static const _viewportLimit = 56;
  final _images = <_Tile, ui.Image>{};
  final _previous = <_Tile>{};
  final _wanted = <_Tile>{};
  List<_Tile> visible = const [];
  int? _level;
  bool pinching = false;
  Size viewport = Size.zero;
  double _density = 1;
  double _widthRatio = 1;
  double _heightRatio = 1;
  double zoom = 1;
  Offset _fitCenter = const Offset(.5, .5);
  Offset _center = const Offset(.5, .5);
  Offset get screenCenter => viewport.center(Offset.zero);
  double get _fitSize => math.min(
    math.max(1.0, viewport.width - 40) / math.max(_widthRatio, 1 / 4096),
    math.max(1.0, viewport.height - 40) / math.max(_heightRatio, 1 / 4096),
  );
  double get _drawingSize => _fitSize * zoom;
  Offset get _drawingOrigin => screenCenter - _center * _drawingSize;

  bool resize(Size size, double density) {
    if (size == viewport && density == _density) return false;
    viewport = size;
    _density = density;
    _updateGrid();
    return true;
  }

  void reset({
    required double widthRatio,
    required double heightRatio,
    required Offset center,
  }) {
    _widthRatio = widthRatio;
    _heightRatio = heightRatio;
    _fitCenter = center;
    fit();
  }

  void fit() {
    zoom = 1;
    _center = _fitCenter;
    _updateGrid();
    notifyListeners();
  }

  Offset modelPoint(Offset point) => (point - _drawingOrigin) / _drawingSize;

  void move(Offset point, Offset anchor, double newZoom) {
    // Even when the initial view excludes outliers, allow zooming back out to
    // the complete drawing without changing its initial scale or center.
    final all = math.min(viewport.width, viewport.height) / _fitSize;
    zoom = newZoom.clamp(math.min(.2, all / 2), 512);
    final center = anchor - (point - screenCenter) / _drawingSize;
    _center = Offset(center.dx.clamp(0, 1), center.dy.clamp(0, 1));
    _updateGrid();
    notifyListeners();
  }

  int _selectLevel(double size) {
    final ideal = math.log(size * _density / _tilePixels) / math.ln2;
    final old = _level;
    // Keep a dead band around both the LOD and tile budget thresholds. Small
    // scale oscillations and pans must not alternate between two line widths.
    var level = old != null && (ideal - old).abs() < .68
        ? old
        // Distant construction marks can put the initial fit at level 11+.
        // Allow the same 512× detail without increasing the tile budget.
        : ideal.round().clamp(0, 23);
    while (level > 0) {
      final count = 1 << level;
      final edge = size / count * (old != null && level > old ? .92 : 1.0);
      int across(double span) => math.min(count, (span / edge).ceil() + 1);
      if (across(viewport.width) * across(viewport.height) <= _viewportLimit) {
        break;
      }
      level--;
    }
    return level;
  }

  void _updateGrid() {
    final origin = _drawingOrigin;
    final size = _drawingSize;
    if (viewport.isEmpty || !size.isFinite || size < 1) return;
    final level = _selectLevel(size);
    if (level != _level) {
      // Retain only the last visible grid, never every intermediate zoom
      // level. These are keys into the same cache, not copies of the images.
      if (_previous.isEmpty) {
        _previous.addAll(
          visible.where((t) => t != _rootTile && _images.containsKey(t)),
        );
      } else if (_previous.first.level == level) {
        _previous.clear();
      }
      _level = level;
    }
    final count = 1 << level;
    final edge = size / count;
    final left = (-origin.dx / edge).floor().clamp(0, count - 1);
    final top = (-origin.dy / edge).floor().clamp(0, count - 1);
    final right = ((viewport.width - origin.dx) / edge).ceil().clamp(1, count);
    final bottom = ((viewport.height - origin.dy) / edge).ceil().clamp(
      1,
      count,
    );
    visible = [
      for (var y = top; y < bottom; y++)
        for (var x = left; x < right; x++) (level: level, x: x, y: y),
    ];
    double distance(_Tile tile) =>
        (_center - Offset((tile.x + .5) / count, (tile.y + .5) / count))
            .distanceSquared;
    visible.sort((a, b) => distance(a).compareTo(distance(b)));
    _wanted
      ..clear()
      ..addAll(visible);
    _trim();
  }

  bool useCachedImage(_Tile tile) {
    final image = _images.remove(tile);
    if (image == null) return false;
    _images[tile] = image;
    return true;
  }

  void storeImage(_Tile tile, ui.Image image) {
    _images[tile] = image;
    _trim();
    notifyListeners();
  }

  void _trim() {
    if (_images.length <= _imageLimit) return;
    // While a replacement is in flight, at most two viewport grids and
    // the overview can be pinned. Trim back to 72 as soon as it lands.
    final expired = _images.keys
        .where(
          (tile) =>
              tile != _rootTile &&
              !_wanted.contains(tile) &&
              !_previous.contains(tile),
        )
        .take(_images.length - _imageLimit)
        .toList();
    for (final tile in expired) {
      _images.remove(tile)!.dispose();
    }
  }

  void finishLevel() {
    if (pinching || _previous.isEmpty) return;
    _previous.clear();
    _trim();
    notifyListeners();
  }

  void clearImages() {
    for (final image in _images.values) {
      image.dispose();
    }
    _images.clear();
    _previous.clear();
    _wanted.clear();
    visible = const [];
    _level = null;
    pinching = false;
  }

  (_Tile, ui.Image)? imageFor(_Tile tile) {
    var level = tile.level;
    var x = tile.x;
    var y = tile.y;
    while (level >= 0) {
      final key = (level: level, x: x, y: y);
      final image = _images[key];
      if (image != null) return (key, image);
      level--;
      x >>= 1;
      y >>= 1;
    }
    return null;
  }
}

class _DrawingPainter extends CustomPainter {
  _DrawingPainter(this.view) : super(repaint: view);
  final _DrawingView view;

  // Thin model-space strokes are antialiased into transparent tiles. Raise
  // their coverage on the dark canvas without filling transparent pixels.
  static const _contrast = ColorFilter.matrix([
    1.12, 0, 0, 0, 18, //
    0, 1.12, 0, 0, 18, //
    0, 0, 1.12, 0, 18, //
    0, 0, 0, 1.8, 0, //
  ]);

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..colorFilter = _contrast
      ..filterQuality = FilterQuality.low
      ..isAntiAlias = false;
    final origin = view._drawingOrigin;
    Rect bounds(_Tile tile) {
      final edge = view._drawingSize / (1 << tile.level);
      return Rect.fromLTRB(
        origin.dx + edge * tile.x,
        origin.dy + edge * tile.y,
        origin.dx + edge * (tile.x + 1),
        origin.dy + edge * (tile.y + 1),
      );
    }

    for (final tile in view.visible) {
      final cached = view.imageFor(tile);
      if (cached == null) continue;
      final (key, image) = cached;
      final factor = 1 << (tile.level - key.level);
      final sourceWidth = image.width / factor;
      final sourceHeight = image.height / factor;
      canvas.drawImageRect(
        image,
        Rect.fromLTWH(
          (tile.x % factor) * sourceWidth,
          (tile.y % factor) * sourceHeight,
          sourceWidth,
          sourceHeight,
        ),
        bounds(tile),
        paint,
      );
    }
    // CAD tiles have transparent backgrounds. Mask out the loading grid
    // before repainting the retained detail at the *current* model transform.
    if (view._previous.isEmpty) return;
    final background = Paint()
      ..color = _background
      ..isAntiAlias = false;
    final viewport = Offset.zero & size;
    for (final tile in view._previous) {
      final rect = bounds(tile);
      if (!rect.overlaps(viewport)) continue;
      final image = view._images[tile]!;
      canvas.drawRect(rect, background);
      canvas.drawImageRect(
        image,
        Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
        rect,
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_DrawingPainter oldDelegate) => view != oldDelegate.view;
}
