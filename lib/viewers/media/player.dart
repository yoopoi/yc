part of 'media.dart';

class _Player extends StatefulWidget {
  const _Player(this.file, this.audio, this.retry);
  final MediaView file;
  final bool audio;
  final VoidCallback retry;

  @override
  State<_Player> createState() => _PlayerState();
}

class _PlayerState extends State<_Player> {
  late final VideoPlayerController _video;
  http.Client? _client;
  bool _error = false;
  bool _subtitleError = false;
  bool _showCaptions = true;
  bool _settings = false;
  SubtitleTrack? _captions;
  int _delay = 0;
  Duration? _drag;

  @override
  void initState() {
    super.initState();
    _video = VideoPlayerController.networkUrl(Uri.parse(widget.file.url));
    _run(() => _video.initialize().timeout(const Duration(seconds: 25)));
    if (widget.file.subtitleUrl != null) _loadCaptions();
  }

  Future<void> _loadCaptions() async {
    if (_client != null) return;
    final client = _client = http.Client();
    try {
      final bytes = await readMedia(
        client,
        widget.file.subtitleUrl!,
        maxBytes: 4 * 1024 * 1024,
      );
      if (!mounted) return;
      _captions = bytes.length < 128 * 1024
          ? SubtitleTrack.fromBytes(bytes)
          : await compute(SubtitleTrack.fromBytes, bytes);
      _subtitleError = false;
    } catch (_) {
      _subtitleError = true;
    } finally {
      client.close();
      _client = null;
      if (mounted) setState(() {});
    }
  }

  @override
  void dispose() {
    _client?.close();
    _video.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    try {
      await action();
    } catch (_) {
      if (mounted) {
        if (_video.value.isPlaying) _video.pause().ignore();
        setState(() => _error = true);
      }
    }
  }

  void _toggle() => _run(_video.value.isPlaying ? _video.pause : _video.play);

  void _mute() => _run(() => _video.setVolume(_video.value.volume > 0 ? 0 : 1));

  void _skip(int seconds) => _run(
    () => _video.seekTo(_video.value.position + Duration(seconds: seconds)),
  );

  void _speed() {
    const speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
    final next =
        (speeds.indexOf(_video.value.playbackSpeed) + 1) % speeds.length;
    _run(() => _video.setPlaybackSpeed(speeds[next]));
  }

  String _time(Duration value) {
    String two(int n) => n.toString().padLeft(2, '0');
    final hours = value.inHours > 0 ? '${value.inHours}:' : '';
    return '$hours${two(value.inMinutes % 60)}:${two(value.inSeconds % 60)}';
  }

  Widget _timeline(VideoPlayerValue value) {
    final position = _drag ?? value.position;
    final ms = value.duration.inMilliseconds;
    String shifted(int seconds) => _time(
      Duration(
        milliseconds: (position.inMilliseconds + 1000 * seconds).clamp(0, ms),
      ),
    );
    final ratio = ms > 0 ? (position.inMilliseconds / ms).clamp(0.0, 1.0) : 0.0;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          Text(_time(position)),
          Expanded(
            child: Semantics(
              label: '播放进度',
              value: _time(position),
              increasedValue: shifted(10),
              decreasedValue: shifted(-10),
              slider: true,
              onIncrease: () => _skip(10),
              onDecrease: () => _skip(-10),
              child: LayoutBuilder(
                builder: (context, bounds) {
                  if (bounds.maxWidth <= 32 || ms <= 0) {
                    return const SizedBox(height: 48);
                  }
                  Duration point(Offset offset) {
                    final fraction = ((offset.dx - 14) / (bounds.maxWidth - 28))
                        .clamp(0, 1);
                    return Duration(milliseconds: (fraction * ms).round());
                  }

                  Future<void> commit(Duration time) async {
                    await _run(() => _video.seekTo(time));
                    if (mounted && _drag == time) setState(() => _drag = null);
                  }

                  return MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapUp: (d) => commit(point(d.localPosition)),
                      onHorizontalDragStart: (d) =>
                          setState(() => _drag = point(d.localPosition)),
                      onHorizontalDragUpdate: (d) =>
                          setState(() => _drag = point(d.localPosition)),
                      onHorizontalDragEnd: (_) => commit(_drag ?? position),
                      onHorizontalDragCancel: () =>
                          setState(() => _drag = null),
                      child: CustomPaint(
                        painter: _TimelinePainter(
                          value,
                          ratio,
                          _drag != null,
                          ui.blue,
                          ui.adaptive(0xffdce4ef, 0xff374153),
                          ui.adaptive(0xff93a4b9, 0xff748397),
                        ),
                        child: const SizedBox(
                          height: 48,
                          width: double.infinity,
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          Text(_time(value.duration)),
        ],
      ),
    );
  }

  Widget _options(VideoPlayerValue value) {
    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        _Action(
          '循环播放',
          () => _run(() => _video.setLooping(!value.isLooping)),
          icon: CupertinoIcons.repeat_1,
          active: value.isLooping,
        ),
        if (_subtitleError)
          _Action('字幕读取失败，点此重试', _loadCaptions)
        else if (_captions != null) ...[
          _Action(
            _showCaptions ? '关闭字幕' : '开启字幕',
            () => setState(() => _showCaptions = !_showCaptions),
            text: _showCaptions ? '字幕开' : '字幕关',
            active: _showCaptions,
          ),
          _Action(
            '字幕提前半秒',
            () => setState(() => _delay -= 500),
            icon: CupertinoIcons.minus,
          ),
          _Action(
            '重置字幕延迟',
            () => setState(() => _delay = 0),
            text:
                '${_delay > 0 ? '+' : ''}${(_delay / 1000).toStringAsFixed(1)} 秒',
          ),
          _Action(
            '字幕推迟半秒',
            () => setState(() => _delay += 500),
            icon: CupertinoIcons.plus,
          ),
        ] else if (!widget.audio)
          Text(
            widget.file.subtitleUrl == null ? '未找到同名 SRT 或 VTT 字幕' : '正在加载字幕',
          ),
      ],
    );
  }

  Widget _controls(VideoPlayerValue value) {
    final speed = value.playbackSpeed.toString().replaceFirst(
      RegExp(r'\.0$'),
      '',
    );
    return ColoredBox(
      color: ui.white,
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_settings) _options(value),
            _timeline(value),
            Wrap(
              alignment: WrapAlignment.center,
              children: [
                _Action(
                  value.volume == 0 ? '取消静音' : '静音',
                  _mute,
                  icon: value.volume == 0
                      ? CupertinoIcons.speaker_slash_fill
                      : CupertinoIcons.speaker_2_fill,
                ),
                _Action(
                  '后退 10 秒',
                  () => _skip(-10),
                  icon: CupertinoIcons.gobackward_10,
                ),
                _Action(
                  value.isPlaying ? '暂停' : '播放',
                  _toggle,
                  icon: value.isPlaying
                      ? CupertinoIcons.pause_fill
                      : CupertinoIcons.play_fill,
                  active: true,
                ),
                _Action(
                  '前进 10 秒',
                  () => _skip(10),
                  icon: CupertinoIcons.goforward_10,
                ),
                _Action(
                  '切换倍速',
                  _speed,
                  text: '$speed×',
                  active: value.playbackSpeed != 1,
                ),
                _Action(
                  '播放与字幕设置',
                  () => setState(() => _settings = !_settings),
                  icon: widget.audio
                      ? CupertinoIcons.ellipsis
                      : CupertinoIcons.captions_bubble,
                  active: _settings || (_captions != null && _showCaptions),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _stage(VideoPlayerValue value, Widget player) {
    final currentTime =
        (_drag ?? value.position) - Duration(milliseconds: _delay);
    final caption = _showCaptions ? _captions?.at(currentTime) ?? '' : '';
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _toggle,
      child: Stack(
        fit: StackFit.expand,
        alignment: Alignment.center,
        children: [
          if (widget.audio)
            Center(
              child: Icon(CupertinoIcons.waveform, size: 70, color: ui.blue),
            )
          else
            ColoredBox(
              color: const Color(0xff030508),
              child: Center(
                child: AspectRatio(
                  aspectRatio: value.aspectRatio,
                  child: player,
                ),
              ),
            ),
          if (value.isBuffering)
            const Center(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Color(0xb0000000),
                  shape: BoxShape.circle,
                ),
                child: Padding(
                  padding: EdgeInsets.all(12),
                  child: CupertinoActivityIndicator(
                    color: ui.onAccent,
                    radius: 12,
                  ),
                ),
              ),
            ),
          if (caption.isNotEmpty)
            Align(
              alignment: const Alignment(0, 0.9),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: const Color(0xbb000000),
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    child: Text(
                      caption,
                      textAlign: TextAlign.center,
                      maxLines: 5,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: ui.onAccent,
                        fontSize: 18,
                        height: 1.35,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: _video,
    child: RepaintBoundary(child: VideoPlayer(_video)),
    builder: (_, value, player) {
      if (_error || value.hasError) {
        return _Failure('无法播放，请检查设备连接和媒体编码', widget.retry);
      }
      if (!value.isInitialized) return const _Loading();
      return CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.space): _toggle,
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _skip(-10),
          const SingleActivator(LogicalKeyboardKey.arrowRight): () => _skip(10),
          const SingleActivator(LogicalKeyboardKey.keyM): _mute,
          const SingleActivator(LogicalKeyboardKey.keyC): () =>
              setState(() => _showCaptions = !_showCaptions),
        },
        child: Focus(
          autofocus: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: _stage(value, player!)),
              _controls(value),
            ],
          ),
        ),
      );
    },
  );
}

class _TimelinePainter extends CustomPainter {
  const _TimelinePainter(
    this.video,
    this.position,
    this.dragging,
    this.accent,
    this.track,
    this.buffer,
  );
  final Color accent, track, buffer;
  final VideoPlayerValue video;
  final double position;
  final bool dragging;

  @override
  void paint(Canvas canvas, Size size) {
    final pen = Paint()
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 4;
    Offset point(double f) =>
        Offset(14 + (size.width - 28) * f.clamp(0, 1), size.height / 2);
    final total = video.duration.inMilliseconds;
    canvas.drawLine(point(0), point(1), pen..color = track);
    pen.color = buffer;
    for (final range in video.buffered) {
      canvas.drawLine(
        point(range.start.inMilliseconds / total),
        point(range.end.inMilliseconds / total),
        pen,
      );
    }
    final thumb = point(position);
    canvas.drawLine(point(0), thumb, pen..color = accent);
    if (dragging) {
      canvas.drawCircle(thumb, 14, pen..color = accent.withValues(alpha: .28));
    }
    canvas.drawCircle(thumb, 7, pen..color = accent);
    canvas.drawCircle(thumb, 4.5, pen..color = ui.onAccent);
  }

  @override
  bool shouldRepaint(_TimelinePainter oldDelegate) =>
      oldDelegate.accent != accent ||
      oldDelegate.track != track ||
      oldDelegate.buffer != buffer ||
      oldDelegate.position != position ||
      oldDelegate.dragging != dragging ||
      oldDelegate.video.buffered != video.buffered ||
      oldDelegate.video.duration != video.duration;
}
