part of 'media.dart';

class _Photo extends StatefulWidget {
  const _Photo(this.file, this.ext, this.retry);
  final MediaView file;
  final String ext;
  final VoidCallback retry;

  @override
  State<_Photo> createState() => _PhotoState();
}

class _PhotoState extends State<_Photo> {
  final _client = http.Client();
  final _transform = TransformationController();
  final _progress = ValueNotifier<double?>(null);
  final _canvas = GlobalKey();
  ImageProvider? _image;
  String? _svg;
  String? _error;
  bool _loading = true;
  bool _playing = true;
  bool _embedded = false;
  // SVG artwork often uses black strokes on a transparent background.
  // An explicit canvas choice survives subsequent app appearance changes.
  bool? _lightOverride;
  bool get _light => _lightOverride ?? (widget.ext == 'svg' || !ui.darkMode);
  int _turns = 0;
  Offset? _tap;
  Offset? _swipeOrigin;
  Offset _swipe = Offset.zero;

  @override
  void initState() {
    super.initState();
    _load();
  }

  ImageProvider _raster(Uint8List bytes, int side) => ResizeImage(
    MemoryImage(bytes),
    policy: ResizeImagePolicy.fit,
    width: side,
    height: side,
  );

  Future<void> _load() async {
    final isSvg = widget.ext == 'svg';
    final isJpeg = const {'jpg', 'jpeg', 'jfif'}.contains(widget.ext);
    try {
      if (cameraExtensions.contains(widget.ext)) {
        final photo = await cameraPreview(
          _client,
          widget.file.url,
          widget.ext,
          cancelled: () => !mounted,
          onProgress: (value) {
            if (mounted) _progress.value = value == 1 ? null : value;
          },
        );
        if (!mounted) return;
        _embedded = photo.embedded;
        _image = _raster(photo.bytes, 3200);
        return;
      }
      final bytes = await readMedia(
        _client,
        widget.file.url,
        maxBytes: (isSvg ? 2 : 48) * 1024 * 1024,
        onProgress: (v) {
          if (mounted) _progress.value = v;
        },
        onFirstScan: isJpeg
            ? (scan) {
                if (mounted) setState(() => _image = _raster(scan, 960));
              }
            : null,
      );
      if (!mounted) return;
      if (isSvg) {
        _svg = safeSvg(bytes);
      } else {
        _image?.evict();
        _image = _raster(bytes, 3200);
      }
    } on FormatException catch (e) {
      _error = e.message;
    } catch (_) {
      _error = '图片读取中断，请检查设备连接';
    } finally {
      _client.close();
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _client.close();
    _image?.evict();
    _transform.dispose();
    _progress.dispose();
    super.dispose();
  }

  double get _scale => _transform.value.getMaxScaleOnAxis();

  void _zoom(double requested, [Offset? focal]) {
    final size = _canvas.currentContext?.size;
    if (size == null) return;
    final zoom = requested.clamp(1.0, 10.0);
    final target = focal ?? size.center(Offset.zero);
    final offset = target - _transform.toScene(target) * zoom;
    _transform.value = Matrix4.identity()
      ..translateByDouble(
        offset.dx.clamp((1 - zoom) * size.width, 0.0),
        offset.dy.clamp((1 - zoom) * size.height, 0.0),
        0,
        1,
      )
      ..scaleByDouble(zoom, zoom, 1, 1);
  }

  void _rotate() {
    _zoom(1);
    setState(() => _turns = (_turns + 1) % 4);
  }

  Widget _decodeFailed(BuildContext context, Object error, StackTrace? stack) =>
      _loading
      ? const _Loading()
      : ColoredBox(
          color: ui.white,
          child: _Failure(
            heifExtensions.contains(widget.ext)
                ? '无法解码此 HEIF 图片，请检查图片是否完整或系统是否支持该编码'
                : '当前设备无法解码此图片',
            widget.retry,
          ),
        );

  Widget _picture() {
    if (_error != null) return _Failure(_error!, widget.retry);
    if (_image == null && _svg == null) {
      return ValueListenableBuilder(
        valueListenable: _progress,
        builder: (_, value, _) => _Loading(value),
      );
    }
    return ColoredBox(
      color: _light ? _lightCanvas : _darkCanvas,
      child: GestureDetector(
        key: _canvas,
        onDoubleTapDown: (details) => _tap = details.localPosition,
        onDoubleTap: () => _zoom(_scale > 1.01 ? 1 : 2.5, _tap),
        child: InteractiveViewer(
          transformationController: _transform,
          onInteractionStart: (details) {
            _swipe = Offset.zero;
            _swipeOrigin = details.pointerCount == 1 && _scale <= 1.01
                ? details.focalPoint
                : null;
          },
          onInteractionUpdate: (details) {
            if (details.pointerCount != 1 || _scale > 1.01) _swipeOrigin = null;
            if (_swipeOrigin != null) {
              _swipe = details.focalPoint - _swipeOrigin!;
            }
          },
          onInteractionEnd: (_) {
            if (_swipeOrigin != null &&
                _scale <= 1.01 &&
                _swipe.dx.abs() >= 48 &&
                _swipe.dx.abs() > _swipe.dy.abs() * 1.5) {
              widget.file.onPhotoSwipe?.call(_swipe.dx < 0);
            }
            _swipeOrigin = null;
          },
          maxScale: 10,
          minScale: 1,
          trackpadScrollCausesScale: true,
          child: RotatedBox(
            quarterTurns: _turns,
            child: _svg != null
                ? SvgPicture.string(
                    _svg!,
                    semanticsLabel: widget.file.name,
                    errorBuilder: _decodeFailed,
                  )
                : TickerMode(
                    enabled: _playing && !ui.reduceMotion,
                    child: Image(
                      image: _image!,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                      semanticLabel: widget.file.name,
                      errorBuilder: _decodeFailed,
                    ),
                  ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.equal): () =>
          _zoom(_scale * 1.5),
      const SingleActivator(LogicalKeyboardKey.minus): () =>
          _zoom(_scale / 1.5),
      const SingleActivator(LogicalKeyboardKey.digit0): () => _zoom(1),
      const SingleActivator(LogicalKeyboardKey.keyR): _rotate,
    },
    child: Focus(
      autofocus: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: _picture()),
          if (_embedded)
            Center(child: ui.txt('RAW · 相机内嵌预览', size: 12, c: ui.sub)),
          if (_image != null || _svg != null)
            ColoredBox(
              color: ui.white,
              child: SafeArea(
                top: false,
                child: Wrap(
                  alignment: WrapAlignment.center,
                  children: [
                    if (!ui.reduceMotion &&
                        const {'gif', 'webp', 'apng'}.contains(widget.ext))
                      _Action(
                        _playing ? '暂停动画' : '继续动画',
                        () => setState(() => _playing = !_playing),
                        icon: _playing
                            ? CupertinoIcons.pause_fill
                            : CupertinoIcons.play_fill,
                      ),
                    _Action(
                      '缩小',
                      () => _zoom(_scale / 1.5),
                      icon: CupertinoIcons.zoom_out,
                    ),
                    ValueListenableBuilder(
                      valueListenable: _transform,
                      builder: (_, value, _) => _Action(
                        '适应窗口',
                        () => _zoom(1),
                        text: '${(_scale * 100).round()}%',
                        active: true,
                      ),
                    ),
                    _Action(
                      '放大',
                      () => _zoom(_scale * 1.5),
                      icon: CupertinoIcons.zoom_in,
                    ),
                    _Action('向右旋转', _rotate, icon: CupertinoIcons.rotate_right),
                    _Action(
                      '切换背景',
                      () => setState(() => _lightOverride = !_light),
                      icon: CupertinoIcons.circle_lefthalf_fill,
                      active: _light,
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    ),
  );
}
