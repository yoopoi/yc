part of '../main.dart';

class _Cover {
  _Cover(J result)
    : image = switch (result['bytes'] ?? result['data']) {
        Uint8List data => data,
        String data => base64Decode(data),
        _ => null,
      },
      durationMs = result['durationMs'] as int?,
      lines = List<String>.from(result['lines'] ?? const []);
  final int? durationMs;
  final Uint8List? image;
  final List<String> lines;
  int get weight => image?.length ?? 1024;
}

// One queue per window. Fast scrolling cancels queued work. Both panes
// share the encoded bytes, so Image.memory also reuses the decoded image.
class _ThumbnailQueue {
  final _recent = <Key, _Cover>{};
  final _waiting = <_ThumbnailState>{};
  final _running = <Key, Future<_Cover?>>{};
  int _bytes = 0, _generation = 0;

  void clear() {
    _generation++;
    _waiting.clear();
    _running.clear();
    for (final cover in _recent.values) {
      if (cover.image != null) unawaited(MemoryImage(cover.image!).evict());
    }
    _recent.clear();
    _bytes = 0;
  }

  _Cover? lookup(Key key) {
    final cached = _recent.remove(key);
    if (cached != null) _recent[key] = cached;
    return cached;
  }

  void enqueue(_ThumbnailState target) {
    _waiting.add(target);
    _drain();
  }

  void _drain() {
    while (_running.length < (reduceMotion ? 1 : 3) && _waiting.isNotEmpty) {
      final target = _waiting.first;
      _waiting.remove(target);
      if (!target.mounted) continue;
      final w = target.widget;
      final key = w.key!;
      final cached = lookup(key);
      if (cached != null) {
        target.show(cached);
        continue;
      }
      final generation = _generation;
      final future = _running.putIfAbsent(
        key,
        () => _fetch(w, generation).whenComplete(() {
          if (generation == _generation) _running.remove(key);
          _drain();
        }),
      );
      future.then(
        target.show,
        onError: (Object _) {
          if (generation == _generation) target.retry();
        },
      );
    }
  }

  Future<_Cover?> _fetch(_Thumbnail w, int generation) async {
    final result = await w.call(w.operation, w.request);
    try {
      if (result.isEmpty || generation != _generation) return null;
      final cover = _Cover(result);
      if (cover.image == null &&
          cover.lines.isEmpty &&
          cover.durationMs == null) {
        return null;
      }
      _recent[w.key!] = cover;
      _bytes += cover.weight;
      while (_recent.length > 96 || _bytes > 8 << 20) {
        _bytes -= _recent.remove(_recent.keys.first)!.weight;
      }
      return cover;
    } catch (_) {
      // A broken file, stale listing or unavailable codec leaves the icon.
      return null;
    }
  }
}

class _Thumbnail extends StatefulWidget {
  const _Thumbnail({
    required super.key,
    required this.call,
    required this.request,
    required this.queue,
    required this.kind,
    required this.fallback,
    this.operation = 'thumbnail',
    this.chatBuilder,
  });
  final Call call;
  final J request;
  final _ThumbnailQueue queue;
  final String kind;
  final FileArt fallback;
  final String operation;
  final Widget Function(_Cover?)? chatBuilder;
  @override
  State<_Thumbnail> createState() => _ThumbnailState();
}

class _ThumbnailState extends State<_Thumbnail> {
  _Cover? _cover;
  Timer? _delay;
  bool _retried = false;
  @override
  void initState() {
    super.initState();
    _cover = widget.queue.lookup(widget.key!);
    if (_cover == null) {
      _delay = Timer(Duration(milliseconds: reduceMotion ? 180 : 60), () {
        widget.queue.enqueue(this);
      });
    }
  }

  void show(_Cover? value) {
    if (mounted && value != null) setState(() => _cover = value);
  }

  // A short network hand-off can abort a request even when the next
  // heartbeat still reports the same peer online. Retry only transport
  // errors, once, and only while this specific version is still visible.
  void retry() {
    if (!mounted || _retried) return;
    _retried = true;
    _delay = Timer(
      const Duration(seconds: 2),
      () => widget.queue.enqueue(this),
    );
  }

  @override
  void dispose() {
    _delay?.cancel();
    widget.queue._waiting.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final art = widget.fallback;
    final cover = _cover;
    if (widget.chatBuilder != null) return widget.chatBuilder!(cover);
    if (cover == null) return art;
    final kind = widget.kind;
    final size = art.size;
    final (label, tint) = switch (kind) {
      'word' => ('W', const Color(0xff1d5ac6)),
      'sheet' => ('X', const Color(0xff0d8454)),
      'slide' => ('P', const Color(0xffc54c26)),
      'pdf' => ('PDF', const Color(0xffd93630)),
      _ => ('', const Color(0x92000000)),
    };
    final document = label.isNotEmpty;
    final portrait = kind == 'word' || kind == 'pdf';
    final wide = kind == 'sheet' || kind == 'slide' || kind == 'video';
    final width = portrait ? size * .76 : size;
    final height = wide ? size * .72 : size;
    final badge = size < 45 ? 13.0 : 20.0;
    final color = paperMode ? ink : tint;
    return FileArt(
      art.file,
      size: size,
      faded: art.faded,
      progress: art.progress,
      thumbnail: ExcludeSemantics(
        child: Stack(
          alignment: Alignment.center,
          children: [
            SizedBox.square(dimension: size),
            Container(
              width: width,
              height: height,
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(
                color: document ? const Color(0xffffffff) : mist,
                borderRadius: BorderRadius.circular(size * .08),
                boxShadow: paperMode
                    ? null
                    : const [
                        BoxShadow(
                          color: Color(0x14000000),
                          blurRadius: 3,
                          offset: Offset(0, 1),
                        ),
                      ],
              ),
              foregroundDecoration: BoxDecoration(
                border: Border.all(
                  color: paperMode ? ink : const Color(0x240e1a28),
                  width: .75,
                ),
                borderRadius: BorderRadius.circular(size * .08),
              ),
              child: cover.image != null
                  ? Image.memory(
                      cover.image!,
                      fit: document ? BoxFit.contain : BoxFit.cover,
                      filterQuality: FilterQuality.medium,
                      errorBuilder: (_, _, _) =>
                          FittedBox(child: FileArt(art.file)),
                    )
                  : _OfficePage(cover.lines, kind, color),
            ),
            if (document || kind == 'video')
              Positioned(
                left: 0,
                bottom: wide ? size * .06 : 0,
                child: Container(
                  decoration: BoxDecoration(
                    color: color,
                    borderRadius: BorderRadius.circular(badge * .22),
                  ),
                  height: badge,
                  width: kind == 'pdf' ? badge * 1.48 : badge,
                  alignment: Alignment.center,
                  child: kind == 'video'
                      ? Icon(
                          CupertinoIcons.play_fill,
                          size: badge * .60,
                          color: const Color(0xffffffff),
                        )
                      : Text(
                          label,
                          textScaler: TextScaler.noScaling,
                          style: TextStyle(
                            fontSize: badge * (kind == 'pdf' ? .50 : .64),
                            fontWeight: FontWeight.w800,
                            height: 1,
                            color: const Color(0xffffffff),
                          ),
                        ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// A miniature of the actual text/table when the Office package did not
// include a page image. Fixed page coordinates do not change with UI scaling.
class _OfficePage extends StatelessWidget {
  const _OfficePage(this.lines, this.kind, this.color);
  final List<String> lines;
  final String kind;
  final Color color;
  @override
  Widget build(BuildContext context) {
    final slide = kind == 'slide', sheet = kind == 'sheet';
    final data = [for (final line in lines) line.split('\t')];
    final columns = data
        .fold<int>(1, (n, row) => row.length > n ? row.length : n)
        .clamp(1, 4);
    Widget text(
      String value,
      double size, {
      bool bold = false,
      Color? c,
      int max = 1,
    }) => Text(
      value,
      textScaler: TextScaler.noScaling,
      maxLines: max,
      overflow: TextOverflow.clip,
      style: style(
        size,
        c ?? const Color(0xff193250),
        bold ? FontWeight.w700 : FontWeight.w400,
      ).copyWith(height: 1.18),
    );
    return FittedBox(
      fit: BoxFit.contain,
      child: SizedBox(
        width: sheet || slide ? 264 : 190,
        height: sheet || slide ? 190 : 250,
        child: ClipRect(
          child: sheet
              ? Table(
                  border: TableBorder.all(
                    color: const Color(0xffbacbc6),
                    width: 1.5,
                  ),
                  children: [
                    for (var row = 0; row < 6; row++)
                      TableRow(
                        decoration: BoxDecoration(
                          color: row == 0
                              ? color
                              : row.isOdd
                              ? const Color(0xffe6f3ed)
                              : const Color(0xffffffff),
                        ),
                        children: [
                          for (var col = 0; col < columns; col++)
                            SizedBox(
                              height: 31,
                              child: Padding(
                                padding: const EdgeInsets.all(4),
                                child: text(
                                  row < data.length && col < data[row].length
                                      ? data[row][col]
                                      : '',
                                  18,
                                  bold: row == 0,
                                  c: row == 0 ? const Color(0xffffffff) : null,
                                ),
                              ),
                            ),
                        ],
                      ),
                  ],
                )
              : Padding(
                  padding: EdgeInsets.all(slide ? 20 : 15),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (slide) ...[
                        const SizedBox(height: 14),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: ColoredBox(
                            color: color,
                            child: const SizedBox(width: 55, height: 7),
                          ),
                        ),
                        const SizedBox(height: 14),
                      ],
                      text(
                        lines.first,
                        slide ? 32 : 24,
                        bold: true,
                        c: slide ? null : color,
                        max: 2,
                      ),
                      const SizedBox(height: 10),
                      if (lines.length > 1)
                        Expanded(
                          child: text(
                            lines.skip(1).join('\n'),
                            slide ? 18 : 16,
                            max: 9,
                          ),
                        ),
                    ],
                  ),
                ),
        ),
      ),
    );
  }
}
