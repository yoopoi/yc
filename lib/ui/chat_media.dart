part of '../main.dart';

bool _isPhotoVideo(J row) =>
    const {'image', 'video'}.contains(chatFileType(row['name']));

String _videoLength(int ms) {
  final seconds = (ms / 1000).ceil();
  String two(int v) => v.toString().padLeft(2, '0');
  return [
    if (seconds >= 3600) (seconds ~/ 3600).toString(),
    two(seconds ~/ 60 % 60),
    two(seconds % 60),
  ].join(':');
}

/// Chat and file browsing share one bounded, lazy decode queue. The cache key
/// includes the conversation because incoming message IDs are peer-scoped.
class _ChatThumb extends StatelessWidget {
  const _ChatThumb({
    required this.host,
    required this.row,
    required this.size,
    this.inline = false,
    this.progress,
  });
  final _Workspace host;
  final J row;
  final double size;
  final double? progress;
  final bool inline;

  @override
  Widget build(BuildContext context) {
    final String name = row['name'] ?? '';
    final kind = thumbnailKind(name);
    final available = row['mine'] == true || row['state'] == 'complete';
    final art = FileArt(
      row,
      size: size.clamp(20, 64),
      progress: progress,
      faded: !available,
    );
    if (!available || kind == null || chatFileType(name) == 'code') {
      return Center(child: art);
    }
    final gif = name.toLowerCase().endsWith('.gif');
    final animate =
        gif && !reduceMotion && !MediaQuery.disableAnimationsOf(context);
    return SizedBox.square(
      dimension: size,
      child: _Thumbnail(
        key: ValueKey((
          'chat',
          row['peer'],
          row['id'],
          name,
          row['size'],
          row['time'],
          animate,
        )),
        call: host.widget.call,
        queue: host._thumbnails,
        operation: 'chatThumbnail',
        kind: kind,
        fallback: art,
        request: {
          'device': row['peer'],
          'id': row['id'],
          if (gif) 'animate': animate,
        },
        chatBuilder: (cover) {
          final document = kind == 'pdf' || officeKind(kind);
          final video = kind == 'video';
          final compact = size < 76;
          final stamp = cover?.durationMs;
          final bytes = cover?.image;
          final fallback = Center(child: art);
          Widget picture = fallback;
          if (bytes != null) {
            picture = TickerMode(
              enabled: animate,
              child: Image(
                image: ResizeImage(
                  MemoryImage(bytes),
                  policy: ResizeImagePolicy.fit,
                  width: 640,
                  height: 640,
                ),
                fit: document || inline && !video
                    ? BoxFit.contain
                    : BoxFit.cover,
                errorBuilder: (_, _, _) => fallback,
              ),
            );
          } else if (cover != null && cover.lines.isNotEmpty) {
            picture = _OfficePage(cover.lines, kind, switch (kind) {
              'sheet' => const Color(0xff0d8454),
              'slide' => const Color(0xffc54c26),
              _ => const Color(0xff1d5ac6),
            });
          }
          final badge = video && stamp != null && stamp > 0
              ? _videoLength(stamp)
              : gif
              ? 'GIF'
              : null;
          final tile = Container(
            decoration: box(
              color: document ? const Color(0xffffffff) : mist,
              r: compact ? 6 : 10,
              border: paperMode || document,
            ),
            clipBehavior: Clip.antiAlias,
            child: Stack(
              fit: StackFit.expand,
              alignment: Alignment.center,
              children: [
                picture,
                if (video && (bytes != null || !compact))
                  Center(
                    child: DecoratedBox(
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: Color(0x99000000),
                      ),
                      child: Padding(
                        padding: EdgeInsets.all(compact ? 5 : 10),
                        child: Icon(
                          CupertinoIcons.play_fill,
                          color: const Color(0xffffffff),
                          size: compact ? 12 : 22,
                          semanticLabel: '播放视频',
                        ),
                      ),
                    ),
                  ),
                if (!compact && badge != null)
                  Positioned(
                    right: 7,
                    bottom: 7,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xb5000000),
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Text(
                        badge,
                        style: const TextStyle(
                          color: Color(0xffffffff),
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );
          return progress == null
              ? tile
              : FileArt(row, size: size, thumbnail: tile, progress: progress);
        },
      ),
    );
  }
}

extension _ChatExport on _Workspace {
  Future<void> _exportOptions(J row, {ValueChanged<String>? feedback}) async {
    final action = await popup<String>(
      row['name'],
      (ctx, _) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_isPhotoVideo(row))
            tile(
              I.images,
              '保存到相册',
              '在系统相册中查看',
              () => Navigator.pop(ctx, 'album'),
            ),
          tile(
            I.download,
            '保存到下载目录',
            '另存独立副本',
            () => Navigator.pop(ctx, 'downloads'),
          ),
          tile(
            I.share,
            '分享给其他应用',
            '打开系统分享面板',
            () => Navigator.pop(ctx, 'share'),
          ),
        ],
      ),
    );
    if (mounted && action != null) {
      await _exportChat(row, action, feedback: feedback);
    }
  }

  Future<void> _exportChat(
    J row,
    String action, {
    ValueChanged<String>? feedback,
  }) async {
    final notify = feedback ?? info;
    try {
      final result = await widget.call('chatExport', {
        'device': row['peer'],
        'id': row['id'],
        'action': action,
      });
      if (!mounted || result['cancelled'] == true || action == 'share') return;
      notify(
        '${action == 'album' ? '已保存到相册' : '已另存'} · ${result['name'] ?? row['name']}',
      );
    } catch (e) {
      if (mounted) notify(errorText(e));
    }
  }
}

class _ChatGallery extends StatefulWidget {
  const _ChatGallery({
    required this.host,
    required this.peer,
    required this.first,
  });
  final _Workspace host;
  final String peer;
  final J first;
  @override
  State<_ChatGallery> createState() => _ChatGalleryState();
}

class _ChatGalleryState extends State<_ChatGallery> {
  late J current = widget.first;
  J? older, newer;
  bool moving = false;
  String? notice;
  Timer? hide;
  bool get android => widget.host.me['platform'] == 'Android';
  void feedback(String value) {
    if (!mounted) return;
    hide?.cancel();
    setState(() => notice = value);
    hide = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => notice = null);
    });
  }

  @override
  void initState() {
    super.initState();
    _neighbors();
  }

  @override
  void dispose() {
    hide?.cancel();
    super.dispose();
  }

  // Resolve only the adjacent IDs. Visited files alone issue a preview ticket
  // and enter "recently used", even across the 100-message chat page boundary.
  Future<void> _neighbors() async {
    final anchor = current['id'];
    Future<J?> query(String direction) async {
      final batch = await widget.host.widget.call('chatSearch', {
        'device': widget.peer,
        'category': 'image',
        'availableOnly': true,
        'anchor': anchor,
        'direction': direction,
        'limit': 1,
      });
      return List<J>.from(batch['messages'] ?? const []).firstOrNull;
    }

    try {
      final sides = await Future.wait([query('older'), query('newer')]);
      if (mounted && anchor == current['id']) {
        setState(() {
          older = sides.first;
          newer = sides.last;
        });
      }
    } catch (e) {
      if (mounted && anchor == current['id']) feedback(errorText(e));
    }
  }

  Future<void> _move(J? row) async {
    if (row == null || moving) return;
    setState(() => moving = true);
    try {
      final next = await widget.host.widget.call('chatPreview', {
        'device': widget.peer,
        'id': row['id'],
      });
      if (!mounted) return;
      if (next['url'] is! String) throw const FormatException('图片不可用');
      setState(() {
        current = {...row, ...next};
        older = newer = null;
        notice = null;
      });
      unawaited(_neighbors());
    } catch (e) {
      feedback(errorText(e));
    } finally {
      if (mounted) setState(() => moving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final name = current['name'] as String;
    final actions = {'device': widget.peer, 'id': current['id']};
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _move(older),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
            _move(newer),
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.pop(context),
      },
      child: Focus(
        autofocus: true,
        child: CupertinoPageScaffold(
          child: SafeArea(
            child: Column(
              children: [
                Row(
                  children: [
                    iconBtn(I.chevronLeft, '返回', () => Navigator.pop(context)),
                    Expanded(child: txt(name, bold: true, size: 15)),
                    iconBtn(
                      I.arrowLeft,
                      '上一张',
                      older == null ? null : () => _move(older),
                      small: true,
                    ),
                    iconBtn(
                      I.arrowRight,
                      '下一张',
                      newer == null ? null : () => _move(newer),
                      small: true,
                    ),
                    if (android)
                      iconBtn(
                        I.share,
                        '保存或分享',
                        () => widget.host._exportOptions({
                          ...current,
                          'peer': widget.peer,
                        }, feedback: feedback),
                      ),
                    iconBtn(I.externalLink, '使用系统应用打开', () async {
                      Navigator.pop(context);
                      await widget.host.run('chatOpen', actions);
                    }, c: blue),
                  ],
                ),
                line,
                Expanded(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      MediaView(
                        key: ValueKey(current['id']),
                        name: name,
                        url: current['url'],
                        onPhotoSwipe: (forward) =>
                            _move(forward ? newer : older),
                      ),
                      if (moving)
                        const Center(child: CupertinoActivityIndicator()),
                      if (notice != null)
                        Positioned(
                          top: 16,
                          left: 12,
                          right: 12,
                          child: Center(
                            child: Container(
                              padding: const EdgeInsets.all(10),
                              decoration: box(color: sheetTone),
                              child: txt(notice!, lines: 2),
                            ),
                          ),
                        ),
                    ],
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
