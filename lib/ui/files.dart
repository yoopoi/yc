part of '../main.dart';

bool _isMoving(J t) =>
    t['state'] == 'running' || t['state'] == 'waiting' && t['accepted'] == true;

bool _canCancel(J t) =>
    const {'running', 'waiting', 'reconnecting'}.contains(t['state']);

bool _awaitingPeer(J t) =>
    t['outgoing'] == true &&
    t['state'] == 'reconnecting' &&
    t['sent'] != true &&
    t['accepted'] != true;

/// Summaries are per target, never averaged across devices or files.
class _TransferStats {
  _TransferStats(List<J> tasks) {
    count = tasks.length;
    for (final task in tasks) {
      final moving = _isMoving(task);
      final state = _awaitingPeer(task)
          ? 'offline'
          : task['drop'] == true && task['state'] == 'waiting'
          ? 'queued'
          : moving && task['outgoing'] == true
          ? 'receiving'
          : task['state'] as String;
      states[state] = (states[state] ?? 0) + 1;
      done += task['done'] as int? ?? 0;
      final length = task['total'] as int? ?? 0;
      total += length;
      if (task['dir'] == true && length == 0 && state != 'complete') {
        unknown = true;
      }
      if (moving) speed += task['speed'] as int? ?? 0;
    }
  }

  final states = <String, int>{};
  int count = 0, done = 0, total = 0, speed = 0;
  bool unknown = false;
  bool get complete => states['complete'] == count;
  bool get paused => states.containsKey('reconnecting');
  bool get active =>
      paused ||
      states.containsKey('running') ||
      states.containsKey('receiving');
  Color get color => complete
      ? adaptive(0xff147657, 0xff72e3ba)
      : states.containsKey('error')
      ? red
      : active
      ? blue
      : sub;
  double get fraction => complete
      ? 1
      : total > 0
      ? (done / total).clamp(0, 1)
      : 0;
  String get progress {
    final amount = unknown
        ? '已传 ${bytes(done)}'
        : '${bytes(done)} / ${bytes(total)}';
    return [
      if (!unknown && (total > 0 || complete))
        '${complete ? 100 : (done * 100) ~/ total}%',
      amount,
      if (speed > 0) '${bytes(speed)}/s',
    ].join('  ·  ');
  }

  String get status {
    const labels = {
      'offline': '等待上线',
      'reconnecting': '断线重连中',
      'receiving': '对方正在接收',
      'running': '传输中',
      'queued': '排队中',
      'waiting': '等待对方接收',
      'error': '传输失败',
      'declined': '对方已拒绝',
      'cancelled': '已取消',
      'complete': '已完成',
    };
    return [
      for (final label in labels.entries)
        if (states.containsKey(label.key))
          count > 1 ? '${states[label.key]} 项${label.value}' : label.value,
    ].join(' · ');
  }
}

const _sortLabels = {'name': '名称', 'time': '修改日期', 'type': '类型', 'size': '大小'};

String _fileType(J file) {
  if (file['dir'] == true) return '文件夹';
  final name = file['name'] as String;
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1 || name.length - dot > 13) return '文件';
  return '${name.substring(dot + 1).toUpperCase()} 文件';
}

// Avoid sorting and copying a large directory on every transfer progress tick.
class _DirectoryRows extends StatefulWidget {
  const _DirectoryRows({
    required this.source,
    required this.owner,
    required this.query,
    required this.order,
    required this.descending,
    required this.builder,
  });
  final List<J> source;
  final String owner, query, order;
  final bool descending;
  final Widget Function(List<J>) builder;
  @override
  State<_DirectoryRows> createState() => _DirectoryRowsState();
}

class _DirectoryRowsState extends State<_DirectoryRows> {
  late List<J> rows = _sorted();
  @override
  void didUpdateWidget(_DirectoryRows oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source ||
        oldWidget.owner != widget.owner ||
        oldWidget.query != widget.query ||
        oldWidget.order != widget.order ||
        oldWidget.descending != widget.descending) {
      rows = _sorted();
    }
  }

  List<J> _sorted() {
    final order = widget.order;
    final files = <({J file, String name, String type})>[];
    for (final e in widget.source) {
      final name = (e['name'] as String).toLowerCase();
      if (!name.contains(widget.query)) continue;
      files.add((
        file: e,
        name: name,
        type: order == 'type' ? _fileType(e) : '',
      ));
    }
    files.sort((a, b) {
      if (a.file['dir'] != b.file['dir']) return a.file['dir'] == true ? -1 : 1;
      final int d = switch (order) {
        'type' => a.type.compareTo(b.type),
        'time' || 'size' => (a.file[order] as int? ?? 0).compareTo(
          b.file[order] as int? ?? 0,
        ),
        _ => a.name.compareTo(b.name),
      };
      if (d != 0) return widget.descending ? -d : d;
      final byName = a.name.compareTo(b.name);
      return byName != 0
          ? byName
          : (a.file['name'] as String).compareTo(b.file['name']);
    });
    return [
      for (final row in files) {...row.file, 'device': widget.owner},
    ];
  }

  @override
  Widget build(BuildContext context) => widget.builder(rows);
}

// The header and all rows consume this same column budget. Keep room for
// actual filenames before introducing optional desktop-only metadata.
class _FileColumns {
  _FileColumns(this.width, this.scale, this.remote, this.desktop);
  final double width, scale;
  final bool remote, desktop;
  bool get detailed => desktop && width >= (remote ? 148 : 118) + 163 * scale;
  double get date =>
      width >= (remote ? 164 : 132) + 350 * scale ? 158 * scale : 0;
  double get size => (date == 0 ? 80 : 96) * scale;
  double get type => width >= 154 + 494 * scale ? 124 * scale : 0;
  double get availability => !remote
      ? 0
      : width >= 180 + 605 * scale
      ? 112 * scale
      : 36;
}

extension _Explorer on _Workspace {
  bool get writable =>
      local ||
      (selected['paired'] == true &&
          selected['online'] == true &&
          selected['stats']?['writable'] == true);
  J? downloaded(J f) {
    final result = state['downloaded']?['${f['device']}/${f['path']}'];
    final current = _scopeOf(f['device']);
    if (current != null &&
        result?['shareId'] != null &&
        result['shareId'] != current) {
      return null;
    }
    return result?['time'] == f['time'] &&
            result?['size'] == f['size'] &&
            result?['stamp'] == f['stamp']
        ? result
        : null;
  }

  Future<void> preview(J f) async {
    final remote = f['device'] != me['id'];
    final cached = downloaded(f);
    final name = f['name'] as String;
    final nativeViewer = _isCad(name) || name.toLowerCase().endsWith('.pdf');
    final useCache =
        remote &&
        cached != null &&
        (nativeViewer || device(f['device'])?['online'] != true);
    if (remote && !useCache && device(f['device'])?['online'] == false) {
      info('设备离线，重连后可以打开未下载的文件');
      return;
    }
    String? subtitle = f['subtitle'];
    final stem = name.contains('.')
        ? name.substring(0, name.lastIndexOf('.')).toLowerCase()
        : name;
    if (supportsMedia(name) && page == 'files') {
      final matches = files.where((e) {
        final n = (e['name'] as String).toLowerCase();
        return (n == '$stem.srt' ||
                n == '$stem.vtt' ||
                n.startsWith('$stem.') &&
                    (n.endsWith('.vtt') || n.endsWith('.srt'))) &&
            e['dir'] != true;
      });
      subtitle = matches.firstOrNull?['path'];
    }
    final item = useCache
        ? {
            ...f,
            'device': me['id'],
            'path': cached['path'],
            'shareId': _scopeOf(me['id']),
          }
        : f;
    final result = await run('preview', {
      ...item,
      if (subtitle != null && !useCache) 'subtitle': subtitle,
    });
    if (result == null || !mounted) return;
    final isRemote = remote && !useCache;
    final shouldDownload = isRemote && cached == null;
    Future<void> external(BuildContext ctx) async {
      Navigator.pop(ctx);
      if (shouldDownload) {
        await transfer(f, me['id'], '');
      } else {
        await run('open', {'path': cached?['path'] ?? item['path']});
      }
    }

    await _viewer(name, item['size'], result, shouldDownload, external);
  }

  Future<void> previewAttachment(String peer, String message) async {
    final args = {'device': peer, 'id': message};
    final result = await run('chatPreview', args);
    if (result == null || !mounted || result['url'] is! String) return;
    if (chatFileType(result['name']) == 'image' &&
        supportsMedia(result['name'])) {
      await Navigator.push<void>(
        context,
        CupertinoPageRoute(
          builder: (_) => _ChatGallery(
            host: this,
            peer: peer,
            first: {...result, 'id': message},
          ),
        ),
      );
      return;
    }
    if (!kIsWeb &&
        me['platform'] == 'Windows' &&
        isWindowsPlaybackFile(result['name'])) {
      // The engine validates the attachment again and opens its local copy.
      await run('chatOpen', args, '已交给系统默认播放器打开');
      return;
    }
    await _viewer(result['name'], result['size'], result, false, (ctx) async {
      Navigator.pop(ctx);
      await run('chatOpen', args);
    });
  }

  bool _isCad(String name) {
    final lower = name.toLowerCase();
    return lower.endsWith('.dxf') || lower.endsWith('.dwg');
  }

  Future<void> _viewer(
    String name,
    int size,
    J result,
    bool shouldDownload,
    Future<void> Function(BuildContext)? external,
  ) async {
    final String url = result['url'];
    if (me['platform'] == 'Android' &&
        const {'htm', 'html'}.contains(name.toLowerCase().split('.').last)) {
      await run('openHtmlFile', {
        'url': url,
        'dark': darkMode,
        'eink': paperMode,
      });
      return;
    }
    await Navigator.push(
      context,
      CupertinoPageRoute(
        builder: (ctx) => CupertinoPageScaffold(
          child: SafeArea(
            child: Column(
              children: [
                SizedBox(
                  height: 56,
                  child: Row(
                    children: [
                      iconBtn(I.chevronLeft, '返回', () => Navigator.pop(ctx)),
                      Expanded(child: txt(name, bold: true, size: 15)),
                      if (wide) txt(bytes(size), c: sub, size: 13),
                      if (external != null)
                        iconBtn(
                          shouldDownload ? I.download : I.externalLink,
                          shouldDownload ? '下载' : '使用系统应用打开',
                          () => external(ctx),
                          c: blue,
                        ),
                    ],
                  ),
                ),
                line,
                Expanded(
                  child: name.toLowerCase().endsWith('.pdf')
                      ? PdfReader(
                          url: url,
                          call: widget.call,
                          remote: shouldDownload,
                        )
                      : _isCad(name)
                      ? CadReader(
                          url: url,
                          remote: shouldDownload,
                          name: name,
                          size: size,
                          call: widget.call,
                        )
                      : supportsMedia(name)
                      ? MediaView(
                          name: name,
                          url: url,
                          subtitleUrl: result['subtitle'],
                        )
                      : DocumentView.remote(name: name, url: url, size: size),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> transfer(J item, String target, String folder) async {
    final result = await _copyWithConflicts('transfer', {
      ...item,
      'to': target,
      'folder': folder,
      'toShare': ?_scopeOf(target),
    });
    if (result != null && result['count'] != 0) info('已加入传输列表');
  }

  Future<void> folderActions() async {
    final key = await popup<String>(
      '文件夹操作',
      (ctx, _) => Column(
        children: [
          for (final (k, icon, title) in [
            if (desktopFiles) ('tab', I.panelsTopLeft, '在新标签页打开'),
            if (desktopFiles) ('other', I.columns2, '在另一窗格中打开'),
            if (writable) ('mkdir', I.folderPlus, '新建文件夹'),
            if (local) ('import', I.filePlus, '导入文件'),
            if (writable) ('paste', I.clipboardPaste, '粘贴到此处'),
            ('sync', I.folderSync, '同步此文件夹'),
            ('choose', I.listChecks, '选择多个项目'),
            ('name', I.arrowDownAZ, '按名称排序'),
            ('type', I.files, '按类型排序'),
            ('size', I.hardDrive, '按大小排序'),
            ('time', I.clock, '按修改时间排序'),
            ('reverse', I.arrowDownUp, reverse ? '升序排列' : '降序排列'),
            ('refresh', I.refreshCw, '刷新'),
            if (kIsWeb && local) ('reveal', I.externalLink, '在资源管理器中定位'),
          ])
            tile(
              icon,
              title,
              null,
              () => Navigator.pop(ctx, k),
              end: k == sort ? Icon(I.check, color: blue) : null,
            ),
        ],
      ),
    );
    if (key == null) return;
    switch (key) {
      case 'tab':
        openFileTab(here.device, here.path);
      case 'other':
        _openAcross(here.device, here.path);
      case 'import':
        await importFiles(here.path);
      case 'mkdir':
        await newFolder();
      case 'paste':
        await clipboard(here.path);
      case 'sync':
        await _newSync();
      case 'choose':
        updateUI(() => selecting = true);
      case 'reverse':
        updateUI(() => reverse = !reverse);
      case 'refresh':
        await load();
      case 'reveal':
        await run('reveal', {'path': here.path});
      default:
        _sortBy(key);
    }
  }

  Future<void> newFolder() async {
    final origin = here;
    final scope = _scopeOf(origin.device);
    final v = await input('新建文件夹', '文件夹名称');
    if (v == null) return;
    if (!mounted || here != origin || _scopeOf(origin.device) != scope) {
      info('文件位置已变化，请重新选择目录');
      return;
    }
    if (await run('change', {
          'action': 'mkdir',
          'shareId': ?scope,
          'device': here.device,
          'path': here.path.isEmpty ? v : '${here.path}/$v',
        }) !=
        null) {
      if (mounted && here == origin && !local) _refreshFiles();
    }
  }

  void cut(J f) {
    clip = {...f, 'cut': true};
    info('已剪切，请在同一设备的目标目录中粘贴');
  }

  Future<void> copy(J f) async {
    clip = f;
    if (f['device'] == me['id']) {
      await run('clip', {...f, 'system': f['dir'] != true}, '已复制，可在其他设备上粘贴');
    } else {
      info('已复制，请前往目标文件夹粘贴');
    }
  }

  Future<void> fileActions(J f) async {
    final key = await popup<String>(
      f['name'],
      (ctx, _) => Column(
        children: [
          for (final (k, icon, title) in [
            ('open', I.folderOpen, '打开'),
            if (desktopFiles && f['dir'] == true)
              ('tab', I.panelsTopLeft, '在新标签页打开'),
            if (desktopFiles && f['dir'] == true)
              ('other', I.columns2, '在另一窗格中打开'),
            if (local)
              ('send', I.send, '发送到设备')
            else
              ('download', I.download, '下载到本机'),
            ('copy', I.copy, '复制'),
            if (writable) ('move', I.scissors, '剪切'),
            ('choose', I.listChecks, '多选'),
            if (writable) ('rename', I.pencil, '重命名'),
            if (local && f['dir'] != true)
              ('external', I.externalLink, '使用其他应用打开'),
            if (local && kIsWeb) ('reveal', I.folderSearch, '在资源管理器中定位'),
            if (writable) ('trash', I.trash2, '移入回收站'),
          ])
            tile(
              icon,
              title,
              null,
              () => Navigator.pop(ctx, k),
              color: k == 'trash' ? red : blue,
            ),
        ],
      ),
    );
    switch (key) {
      case 'open':
        if (f['dir'] == true) {
          go('files', id: f['device'], path: f['path']);
        } else {
          await preview(f);
        }
      case 'tab':
        openFileTab(f['device'], f['path']);
      case 'other':
        _openAcross(f['device'], f['path']);
      case 'download':
        await transfer(f, me['id'], '');
      case 'send':
        await sendItems([f]);
      case 'choose':
        updateUI(() {
          selecting = true;
          marked.add(f['path']);
        });
      case 'move':
        cut(f);
      case 'copy':
        await copy(f);
      case 'rename':
        final name = await input('重命名', '新名称', initial: f['name']);
        if (name != null && name != f['name']) {
          await run('change', {...f, 'action': 'rename', 'newName': name});
          await load();
        }
      case 'external':
        await run('open', f);
      case 'reveal':
        await run('reveal', f);
      case 'trash':
        await removeItems([f]);
    }
  }

  Future<void> removeItems(List<J> items) async {
    if (items.isEmpty || !writable) return;
    final origin = here;
    final tab = _inExplorer ? _book.current : null;
    bool atOrigin() =>
        here == origin && (_inExplorer ? _book.current : null) == tab;
    final id = origin.device;
    final scope = _scopeOf(id);
    final hidden = query.isEmpty
        ? 0
        : items
              .where(
                (f) => !(f['name'] as String).toLowerCase().contains(query),
              )
              .length;
    final warning = hidden > 0 ? '\n其中 $hidden 项被当前搜索条件隐藏。' : '';
    if (!await confirm(
      '移入回收站',
      '将 ${items.length} 项移到「${selected['name']}」共享目录中的 .syncdesk-trash 文件夹，可在系统文件管理器中找回。$warning',
    )) {
      return;
    }
    if (!mounted || !atOrigin() || !writable) return;
    if (!_removingFrom.add(id)) {
      info('此设备正在移入回收站，请稍后重试');
      return;
    }
    final removed = <String>{};
    try {
      try {
        for (final f in items) {
          if (!mounted) return;
          if (_scopeOf(id) != scope) {
            throw const FormatException('共享目录已更改，操作已停止');
          }
          await widget.call('change', {
            'device': id,
            'path': f['path'],
            'action': 'trash',
            'shareId': ?scope,
          });
          removed.add(f['path'] as String);
        }
      } catch (e) {
        info('已移入回收站 ${removed.length}/${items.length} 项，${errorText(e)}');
      }
      // Consume the last revision before allowing periodic list refreshes.
      if (busy) await _polling?.future;
      if (mounted) await poll();
    } finally {
      _removingFrom.remove(id);
    }
    if (!mounted || _scopeOf(id) != scope) return;
    if (atOrigin()) {
      updateUI(() {
        marked.removeAll(removed);
        if (marked.isEmpty) {
          selecting = false;
          preferred = null;
        }
      });
    } else if (tab != null && tab.place == origin) {
      tab.marks.removeAll(removed);
      if (tab.marks.isEmpty) tab.clearSelection();
    }
    for (final pane in [_host, if (_splitVisible) ?_right]) {
      if (pane.here == origin) pane._refreshFiles();
    }
  }

  void openItem(J f) {
    if (wide && HardwareKeyboard.instance.isControlPressed) {
      selecting = true;
    }
    if (selecting) {
      updateUI(() {
        if (!marked.add(f['path'])) marked.remove(f['path']);
      });
      return;
    }
    if (f['dir'] == true) {
      go('files', id: f['device'], path: f['path']);
    } else {
      preview(f);
    }
  }

  void _sortBy(String key) {
    updateUI(() {
      reverse = key == sort ? !reverse : false;
      sort = key;
    });
  }

  Future<void> _sortMenu() async {
    final choice = await popup<String>(
      '排序方式',
      (ctx, _) => Column(
        children: [
          for (final e in _sortLabels.entries)
            tile(
              switch (e.key) {
                'name' => I.arrowDownAZ,
                'time' => I.clock,
                'type' => I.files,
                _ => I.hardDrive,
              },
              e.value,
              null,
              () => Navigator.pop(ctx, e.key),
              end: e.key == sort ? Icon(I.check, color: blue) : null,
            ),
          gap,
          line,
          gap,
          for (final descending in [false, true])
            tile(
              descending ? I.arrowDown : I.arrowUp,
              descending ? '降序' : '升序',
              null,
              () => Navigator.pop(ctx, descending ? 'desc' : 'asc'),
              end: reverse == descending ? Icon(I.check, color: blue) : null,
            ),
        ],
      ),
    );
    if (choice == null) return;
    updateUI(() {
      if (_sortLabels.containsKey(choice)) {
        sort = choice;
      } else {
        reverse = choice == 'desc';
      }
    });
  }

  Widget _middleOpen(String id, String path, Widget child) => GestureDetector(
    onTertiaryTapUp: (_) => openFileTab(id, path),
    child: child,
  );

  Widget _pathShortcut(String path, Widget child) => desktopFiles
      ? pathDropZone(path, _middleOpen(here.device, path, child))
      : child;

  Widget fileBreadcrumbs() {
    final paths = here.path.isEmpty ? <String>[] : here.path.split('/');
    final height = wide ? 36.0 : 44.0;
    final parent = paths.isEmpty ? '' : paths.take(paths.length - 1).join('/');
    final up = iconBtn(
      I.arrowUp,
      '上级目录',
      paths.isEmpty ? null : () => go('files', id: here.device, path: parent),
      small: wide,
    );
    return Row(
      children: [
        paths.isEmpty ? up : _pathShortcut(parent, up),
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: SingleChildScrollView(
              // Anchor to the current folder even if ancestor names overflow.
              key: ValueKey((here.device, here.path)),
              reverse: true,
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (int i = 0; i <= paths.length; i++) ...[
                    if (i > 0) Icon(I.chevronRight, color: sub, size: 13),
                    _pathShortcut(
                      paths.take(i).join('/'),
                      Hit(
                        Container(
                          height: height,
                          constraints: BoxConstraints(
                            maxWidth: wide ? 170 : 148,
                          ),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (i == 0) ...[
                                Icon(
                                  isMobilePlatform(selected['platform'])
                                      ? I.smartphone
                                      : I.monitor,
                                  size: 16,
                                  color: paperMode ? ink : blue,
                                ),
                                const SizedBox(width: 7),
                              ],
                              Flexible(
                                child: txt(
                                  i == 0 ? selected['name'] : paths[i - 1],
                                  size: 13,
                                  bold: i == paths.length,
                                  c: i == paths.length ? ink : sub,
                                ),
                              ),
                            ],
                          ),
                        ),
                        () => go(
                          'files',
                          id: here.device,
                          path: paths.take(i).join('/'),
                        ),
                        hint: '转到 ${i == 0 ? selected['name'] : paths[i - 1]}',
                        radius: 6,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _command(
    IconData icon,
    String label,
    VoidCallback action, {
    bool showLabel = true,
    Color? color,
  }) {
    if (!showLabel) {
      return iconBtn(icon, label, action, c: color ?? ink, small: wide);
    }
    return Hit(
      Container(
        height: wide ? 36 : 46,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 17, color: paperMode ? ink : color ?? blue),
            const SizedBox(width: 7),
            txt(label, size: 13, bold: true, c: color ?? ink),
          ],
        ),
      ),
      action,
      hint: label,
      radius: 7,
    );
  }

  Widget _toolStrip(_FileColumns cols, List<J> picked, {bool short = false}) {
    final room = cols.width / cols.scale;
    if (!wide) {
      return Column(
        children: [
          Row(
            children: [
              Expanded(child: searchBox('搜索当前文件夹')),
              if (local) ...[
                tiny,
                iconBtn(
                  I.filePlus,
                  '导入文件',
                  () => importFiles(here.path),
                  c: blue,
                ),
              ],
              iconBtn(I.arrowDownUp, '排序方式', _sortMenu),
            ],
          ),
          if (!short) ...[
            const SizedBox(height: 4),
            Row(
              children: [
                Expanded(child: fileBreadcrumbs()),
                if (writable) ...[
                  iconBtn(I.folderPlus, '新建文件夹', newFolder, c: blue),
                  iconBtn(I.clipboardPaste, '粘贴', () => clipboard(here.path)),
                ] else
                  _readOnly(),
              ],
            ),
          ],
        ],
      );
    }
    final single = selecting && picked.length == 1;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
      child: Row(
        children: [
          if (writable) ...[
            if (room >= 485)
              button(
                I.folderPlus,
                '新建文件夹',
                newFolder,
                compact: true,
                primary: true,
              )
            else
              _command(
                I.folderPlus,
                '新建文件夹',
                newFolder,
                showLabel: false,
                color: blue,
              ),
            tiny,
            if (local)
              _command(
                I.filePlus,
                '导入',
                () => importFiles(here.path),
                showLabel: room >= 560,
              ),
            _command(
              I.clipboardPaste,
              '粘贴',
              () => clipboard(here.path),
              showLabel: room >= 560,
            ),
          ] else ...[
            _readOnly(),
            if (room >= 615 && !single) ...[
              gap,
              txt(
                _offlineFolder ? '设备离线，重连后自动刷新' : '对方可在设备详情中开启写入',
                size: 12,
                c: sub,
              ),
            ],
          ],
          if (single) ...[
            Container(
              height: 18,
              width: 1,
              color: edge,
              margin: const EdgeInsets.symmetric(horizontal: 6),
            ),
            iconBtn(I.copy, '复制', () => copy(picked.single), small: true),
            if (writable)
              iconBtn(I.scissors, '剪切', () => cut(picked.single), small: true),
          ],
          const Spacer(),
          _command(
            reverse ? I.arrowDown : I.arrowUp,
            '排序',
            _sortMenu,
            showLabel: room >= 560,
          ),
          tiny,
          _command(
            selecting ? I.x : I.listChecks,
            selecting ? '取消选择' : '多选',
            selecting ? back : () => updateUI(() => selecting = true),
            showLabel: room >= 520,
          ),
        ],
      ),
    );
  }

  Widget _readOnly() => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
    decoration: box(color: mist, r: 6, border: paperMode),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(_offlineFolder ? I.unplug : I.lockKeyhole, size: 14, color: sub),
        tiny,
        txt(
          _offlineFolder && !wide ? '离线' : '只读',
          c: sub,
          size: 12,
          bold: true,
        ),
      ],
    ),
  );

  Widget _checkBox(
    bool checked,
    VoidCallback action,
    String label, {
    bool partial = false,
  }) {
    final filled = checked || partial;
    return Semantics(
      checked: checked,
      mixed: partial,
      child: Hit(
        SizedBox.square(
          dimension: 34,
          child: Center(
            child: Container(
              width: 16,
              height: 16,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(4),
                color: filled ? (paperMode ? ink : actionFill) : null,
                border: filled
                    ? null
                    : Border.all(
                        color: paperMode
                            ? ink
                            : adaptive(0xff96a7bd, 0xff7186a2),
                      ),
              ),
              child: filled
                  ? Icon(partial ? I.minus : I.check, color: onAccent, size: 13)
                  : null,
            ),
          ),
        ),
        action,
        hint: label,
        radius: 6,
      ),
    );
  }

  Widget _orderCell(String key, {bool right = false}) {
    final active = sort == key;
    final color = active ? blue : sub;
    return Hit(
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Row(
          mainAxisAlignment: right
              ? MainAxisAlignment.end
              : MainAxisAlignment.start,
          children: [
            if (active && right)
              Icon(
                reverse ? I.chevronDown : I.chevronUp,
                size: 15,
                color: color,
              ),
            Flexible(
              child: txt(_sortLabels[key]!, c: color, size: 12, bold: true),
            ),
            if (active && !right)
              Icon(
                reverse ? I.chevronDown : I.chevronUp,
                size: 15,
                color: color,
              ),
          ],
        ),
      ),
      () => _sortBy(key),
      hint: '按${_sortLabels[key]}${active && !reverse ? '降序' : '升序'}排列',
      radius: 5,
    );
  }

  Widget _fileCells(
    _FileColumns columns, {
    required Widget check,
    required Widget name,
    required Widget time,
    required Widget type,
    required Widget size,
    required Widget status,
    required Widget menu,
    bool heading = false,
  }) {
    Widget cell(double width, Widget child) => Container(
      width: width,
      decoration: heading
          ? BoxDecoration(
              border: Border(left: BorderSide(color: paperMode ? ink : edge)),
            )
          : null,
      child: child,
    );
    return Row(
      children: [
        check,
        Expanded(child: name),
        if (columns.remote) cell(columns.availability, status),
        if (columns.date > 0) cell(columns.date, time),
        if (columns.type > 0) cell(columns.type, type),
        cell(columns.size, size),
        SizedBox(width: 36, child: menu),
      ],
    );
  }

  Widget _columnTitles(_FileColumns columns, List<J> shown, int selectedCount) {
    final all = shown.isNotEmpty && selectedCount == shown.length;
    return Container(
      height: 38,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: mist,
        border: Border(bottom: BorderSide(color: paperMode ? ink : edge)),
      ),
      child: _fileCells(
        columns,
        heading: true,
        check: shown.isEmpty
            ? const SizedBox(width: 34)
            : _checkBox(
                all,
                () => _toggleAll(shown, all),
                all ? '取消全选' : '全选',
                partial: selectedCount > 0 && !all,
              ),
        name: _orderCell('name'),
        time: _orderCell('time'),
        type: _orderCell('type'),
        size: _orderCell('size', right: true),
        status: Center(child: txt('状态', size: 12, bold: true, c: sub)),
        menu: const SizedBox.shrink(),
      ),
    );
  }

  void _toggleAll(List<J> shown, bool all) => updateUI(() {
    final paths = shown.map((f) => f['path'] as String);
    if (all) {
      marked.removeAll(paths);
    } else {
      marked.addAll(paths);
    }
    selecting = marked.isNotEmpty;
  });

  Widget fileVisual(J f, {double size = 38, J? active}) {
    final art = FileArt(
      f,
      size: size,
      faded: f['device'] != me['id'] && downloaded(f) == null,
      progress: active == null ? null : _TransferStats([active]).fraction,
    );
    if (f['dir'] == true || state['thumbnails'] != true) return art;
    final kind = thumbnailKind(f['name']);
    final owner = f['device'] as String;
    final source = device(owner);
    final scope = f['shareId'] ?? _scopeOf(owner);
    if (scope == null ||
        scope != _scopeOf(owner) ||
        kind == null ||
        source == null ||
        (owner != me['id'] &&
            (source['paired'] != true ||
                source['online'] == true &&
                    source['stats']?['thumbnails'] != true))) {
      return art;
    }
    final request = <String, dynamic>{
      'device': owner,
      'shareId': scope,
      'path': f['path'],
      'time': f['time'],
      'size': f['size'],
      'stamp': ?f['stamp'],
    };
    return _Thumbnail(
      key: ValueKey((
        owner,
        scope,
        f['path'],
        f['time'],
        f['size'],
        f['stamp'],
        source['online'],
      )),
      kind: kind,
      request: request,
      call: widget.call,
      queue: _host._thumbnails,
      fallback: art,
    );
  }

  Widget _availability(J file, J? active, {bool label = false}) {
    final stored = downloaded(file) != null;
    final waiting = active?['state'] == 'reconnecting';
    final text = waiting
        ? '重连中'
        : active != null
        ? '传输中'
        : stored
        ? '已下载'
        : '未下载';
    final icon = waiting
        ? I.refreshCw
        : active != null
        ? I.arrowDownToLine
        : stored
        ? I.circleCheck
        : I.cloud;
    final color = paperMode
        ? ink
        : active != null
        ? blue
        : stored
        ? adaptive(0xff117451, 0xff66dbaf)
        : sub;
    return Semantics(
      label: text,
      excludeSemantics: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 16, color: color),
          if (label) ...[tiny, Flexible(child: txt(text, size: 12, c: color))],
        ],
      ),
    );
  }

  Widget _metadata(String text, {bool right = false}) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 10),
    child: Align(
      alignment: right ? Alignment.centerRight : Alignment.centerLeft,
      child: txt(text, c: sub, size: 12),
    ),
  );

  Widget _entry(J f, _FileColumns cols, J? active) {
    final name = f['name'] as String;
    final chosen = marked.contains(f['path']);
    final folder = f['dir'] == true;
    final select = selecting || chosen;
    final menu = select && (!cols.detailed || grid)
        ? SizedBox.square(
            dimension: wide ? 36 : 44,
            child: Icon(
              chosen ? I.circleCheck : I.circle,
              color: chosen ? blue : sub,
              size: 20,
            ),
          )
        : iconBtn(I.ellipsis, '更多操作', () => fileActions(f), small: wide);
    final status = _availability(
      f,
      active,
      label: cols.detailed && !grid && cols.availability > 36,
    );
    final Widget body;
    if (grid) {
      body = Stack(
        children: [
          Center(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 17, 8, 0),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    height: 78,
                    child: Center(
                      child: fileVisual(
                        f,
                        size: folder ? 66 : 78,
                        active: active,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    name,
                    maxLines: 2,
                    style: style(
                      13,
                      ink,
                      chosen ? FontWeight.w600 : FontWeight.w400,
                    ),
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ),
          if (!local) Positioned(left: 8, top: 10, child: status),
          Positioned(right: 0, top: 0, child: menu),
        ],
      );
    } else if (cols.detailed) {
      body = _fileCells(
        cols,
        check: _checkBox(
          chosen,
          () => updateUI(() {
            if (!marked.add(f['path'])) marked.remove(f['path']);
            selecting = marked.isNotEmpty;
          }),
          chosen ? '取消选择 $name' : '选择 $name',
        ),
        name: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 9),
          child: Row(
            children: [
              fileVisual(f, size: 30, active: active),
              gap,
              Expanded(child: txt(name, bold: chosen)),
            ],
          ),
        ),
        time: _metadata(when(f['time'])),
        type: _metadata(_fileType(f)),
        size: _metadata(folder ? '—' : bytes(f['size']), right: true),
        status: status,
        menu: menu,
      );
    } else {
      body = Row(
        children: [
          const SizedBox(width: 5),
          fileVisual(f, size: 38, active: active),
          gap,
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                txt(name, bold: chosen),
                const SizedBox(height: 3),
                txt(
                  '${folder ? '文件夹' : bytes(f['size'])}  ·  ${when(f['time'])}',
                  size: 12,
                  c: sub,
                ),
              ],
            ),
          ),
          if (!local) ...[tiny, status],
          menu,
        ],
      );
    }
    final row = Padding(
      padding: grid
          ? EdgeInsets.zero
          : const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      child: Semantics(
        selected: chosen,
        child: Container(
          padding: grid ? null : const EdgeInsets.symmetric(horizontal: 3),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(7),
            color: chosen ? adaptive(0xffdfedff, 0xff203f63) : null,
            border: chosen && paperMode ? Border.all(color: ink) : null,
          ),
          child: Hit(
            body,
            () => openItem(f),
            hover: chosen
                ? adaptive(0xffcfe5ff, 0xff29517b)
                : adaptive(0xffeff5fd, 0xff1c2b40),
            secondary: () => fileActions(f),
            radius: 7,
          ),
        ),
      ),
    );
    if (!desktopFiles) return row;
    final child = folder ? _middleOpen(f['device'], f['path'], row) : row;
    return draggableEntry(f, child);
  }

  Widget _clearSearch() => button(
    I.x,
    '清除搜索',
    () => updateUI(() {
      search.clear();
      query = '';
    }),
    compact: wide,
  );

  Widget _panelEmpty(
    IconData icon,
    String title,
    String detail, {
    Widget? action,
  }) => Center(
    child: SingleChildScrollView(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 410),
        child: empty(icon, title, detail, action: action),
      ),
    ),
  );

  Widget _directoryBody(_FileColumns cols, List<J> shown) {
    if (_offlineFolder && files.isEmpty) {
      return _panelEmpty(
        I.unplug,
        '设备离线',
        '请保持对方应用在前台，连接恢复后会自动刷新此目录。',
        action: button(I.refreshCw, '重新连接', refresh, compact: wide),
      );
    }
    if (loading) {
      return Center(
        child: CupertinoActivityIndicator(color: sub, animating: !reduceMotion),
      );
    }
    if (error != null && !_offlineFolder) {
      return _panelEmpty(
        I.unplug,
        '无法读取目录',
        error!,
        action: button(I.refreshCw, '重试', load, compact: wide),
      );
    }
    if (shown.isEmpty) {
      if (query.isNotEmpty) {
        return _panelEmpty(
          I.search,
          '没有匹配的项目',
          '检查名称，或清除搜索以查看此文件夹的全部内容。',
          action: _clearSearch(),
        );
      }
      return _panelEmpty(
        I.folderOpen,
        '文件夹为空',
        desktopFiles && writable
            ? '从其他标签页或 Windows 资源管理器拖入文件和文件夹，即可复制到这里。'
            : local
            ? '在此导入文件后，已配对的设备就能浏览它们。'
            : writable
            ? '可以新建文件夹或粘贴已复制的文件。'
            : '这里还没有文件。',
        action: local
            ? button(
                I.filePlus,
                '导入文件',
                () => importFiles(here.path),
                compact: wide,
                primary: true,
              )
            : writable
            ? button(I.folderPlus, '新建文件夹', newFolder, compact: wide)
            : null,
      );
    }
    final active = <String, J>{};
    for (final t in tasks) {
      if (t['outgoing'] != true &&
          t['external'] != true &&
          t['chat'] != true &&
          t['from'] == here.device &&
          (_isMoving(t) || t['state'] == 'reconnecting')) {
        active.putIfAbsent(t['path'], () => t);
      }
    }
    Widget buildRow(BuildContext _, int index) {
      final file = shown[index];
      return KeyedSubtree(
        key: ValueKey(file['path']),
        child: _entry(file, cols, active[file['path']]),
      );
    }

    final key = PageStorageKey((
      desktopFiles ? fileTabId : 0,
      here.device,
      here.path,
      query,
      grid,
    ));
    if (grid) {
      return GridView.builder(
        key: key,
        padding: const EdgeInsets.all(8),
        gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 160,
          mainAxisExtent: 126 + 42 * cols.scale,
          crossAxisSpacing: 5,
          mainAxisSpacing: 6,
        ),
        itemCount: shown.length,
        itemBuilder: buildRow,
      );
    }
    return ListView.builder(
      key: key,
      padding: const EdgeInsets.symmetric(vertical: 4),
      itemCount: shown.length,
      itemExtent: cols.detailed ? 28 + 22 * cols.scale : 24 + 42 * cols.scale,
      itemBuilder: buildRow,
    );
  }

  Future<void> _sendSelection(List<J> picked) async {
    if (local) {
      await sendItems(picked);
    } else {
      final source = here;
      final tab = _book.current;
      final result = await _copyWithConflicts('dropTransfer', {
        'items': picked,
        'to': me['id'],
        'toShare': ?_scopeOf(me['id']),
        'folder': '',
      });
      if (mounted &&
          result != null &&
          result['count'] != 0 &&
          source == here &&
          tab == _book.current) {
        go('tasks');
      }
    }
  }

  Widget _fileStatus(
    _FileColumns cols,
    List<J> shown,
    List<J> picked,
    int visibleCount,
  ) {
    final room = cols.width / cols.scale;
    final hidden = picked.length - visibleCount;
    final all = shown.isNotEmpty && visibleCount == shown.length;
    final desktopCheck = cols.detailed && !grid;
    final compact = room < 350;
    final detail = isMobilePlatform(selected['platform'])
        ? I.smartphone
        : I.monitor;
    return Container(
      height: selecting
          ? (hidden > 0 ? (cols.scale * 37 + 8).clamp(56.0, 88.0) : 56)
          : wide
          ? 40
          : 48,
      padding: EdgeInsets.symmetric(horizontal: wide ? 12 : 4),
      decoration: BoxDecoration(
        color: selecting ? pale : sheetTone,
        border: Border(top: BorderSide(color: paperMode ? ink : edge)),
      ),
      child: Row(
        children: [
          if (selecting) ...[
            if (!wide) iconBtn(I.x, '取消选择', back),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  txt('已选 ${picked.length} 项', size: 13, c: blue, bold: true),
                  if (hidden > 0) txt('$hidden 项已隐藏', size: 11, c: sub),
                ],
              ),
            ),
            if (!desktopCheck)
              iconBtn(
                I.listChecks,
                all ? '取消全选' : '全选',
                shown.isEmpty ? null : () => _toggleAll(shown, all),
                small: wide,
                c: all ? blue : sub,
              ),
            if (writable)
              iconBtn(
                I.trash2,
                '移入回收站',
                picked.isEmpty ? null : () => removeItems(picked),
                c: red,
                small: wide,
              ),
            if (picked.isNotEmpty) ...[
              if (wide) gap,
              if (compact)
                DecoratedBox(
                  decoration: box(
                    color: paperMode ? ink : actionFill,
                    r: 8,
                    border: false,
                  ),
                  child: Hit(
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 13,
                        vertical: 12,
                      ),
                      child: txt(
                        local ? '发送' : '下载',
                        size: 13,
                        c: onAccent,
                        bold: true,
                      ),
                    ),
                    () => _sendSelection(picked),
                    hover: paperMode ? ink : adaptive(0xff145ed0, 0xff1b58be),
                  ),
                )
              else
                button(
                  local ? I.send : I.download,
                  local ? '发送' : '下载',
                  () => _sendSelection(picked),
                  primary: true,
                  compact: wide,
                ),
            ],
          ] else ...[
            if (wide) ...[Icon(detail, size: 15, color: sub), tiny],
            Expanded(
              child: txt(
                _offlineFolder
                    ? '离线 · 上次读取 ${shown.length} 项'
                    : query.isEmpty
                    ? '${shown.length} 个项目'
                    : '匹配 ${shown.length} / ${files.length} 项',
                size: 12,
                c: sub,
              ),
            ),
            if (desktopFiles && writable && room >= (local ? 440 : 650)) ...[
              Icon(I.folderInput, size: 15, color: sub),
              tiny,
              txt('拖入文件或文件夹以复制', size: 12, c: sub),
              if (!local) space,
            ],
            if (!local && room >= 320) ...[
              Icon(I.cloud, size: 15, color: sub),
              tiny,
              txt('未下载', size: 12, c: sub),
              if (wide || room >= 405) ...[
                gap,
                Icon(I.circleCheck, size: 15, color: paperMode ? ink : green),
                tiny,
                txt('已下载', size: 12, c: sub),
              ],
              gap,
            ],
            if (!wide)
              _command(
                I.listChecks,
                '多选',
                () => updateUI(() => selecting = true),
                color: blue,
              ),
          ],
        ],
      ),
    );
  }

  Widget explorer() => _DirectoryRows(
    source: files,
    owner: here.device,
    query: query,
    order: sort,
    descending: reverse,
    builder: (shown) => LayoutBuilder(
      builder: (context, bounds) {
        final scale = (MediaQuery.textScalerOf(context).scale(14) / 14).clamp(
          1.0,
          2.5,
        );
        final cols = _FileColumns(bounds.maxWidth - 2, scale, !local, wide);
        final picked = <J>[
          if (selecting)
            for (final f in files)
              if (marked.contains(f['path'])) {...f, 'device': here.device},
        ];
        final visibleCount = marked.isEmpty
            ? 0
            : shown.where((f) => marked.contains(f['path'])).length;
        final short = bounds.maxHeight < 205;
        final body = _directoryBody(cols, shown);
        return Padding(
          padding: EdgeInsets.only(bottom: wide && !short ? 16 : 0),
          child: Column(
            children: [
              // Keep the same search field mounted as the phone IME opens.
              if (!wide && bounds.maxHeight >= 52)
                _toolStrip(cols, picked, short: short),
              Expanded(
                child: Container(
                  decoration: box(
                    r: wide ? 12 : 0,
                    color: sheetTone,
                    border: wide,
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      if (wide && bounds.maxHeight > 152)
                        _toolStrip(cols, picked),
                      if (!short && cols.detailed && wide && !grid)
                        _columnTitles(cols, shown, visibleCount)
                      else if (!short)
                        line,
                      Expanded(
                        child: desktopFiles ? directoryDropZone(body) : body,
                      ),
                      if (!short ||
                          (selecting && bounds.maxHeight > (wide ? 96 : 142)))
                        _fileStatus(cols, shown, picked, visibleCount),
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

  Widget recentRow(J f, {bool historyView = false}) => LayoutBuilder(
    builder: (context, bounds) {
      final room =
          bounds.maxWidth /
          (MediaQuery.textScalerOf(context).scale(14) / 14).clamp(1.0, 2.5);
      final detail = historyView && room >= 630;
      final owner = f['device'];
      final source = device(owner);
      final isLocal = owner == me['id'];
      final cached = isLocal ? null : downloaded(f);
      final showFolder =
          historyView &&
          (isLocal || source?['online'] == true || cached != null);
      final active = tasks
          .where(
            (t) =>
                t['chat'] != true &&
                t['external'] != true &&
                t['outgoing'] != true &&
                t['from'] == owner &&
                t['path'] == f['path'] &&
                (_isMoving(t) || t['state'] == 'reconnecting'),
          )
          .firstOrNull;
      void locate() {
        final useCache =
            !isLocal && source?['online'] != true && cached != null;
        final path = (useCache ? cached['path'] : f['path']) as String;
        final slash = path.lastIndexOf('/');
        go(
          'files',
          id: useCache ? me['id'] : owner,
          path: slash < 0 ? '' : path.substring(0, slash),
        );
      }

      final sourceName = source?['name'] ?? f['source'] ?? '未知设备';
      return Hit(
        Padding(
          padding: EdgeInsets.symmetric(
            horizontal: historyView ? 10 : 4,
            vertical: 9,
          ),
          child: Row(
            children: [
              fileVisual(f, size: detail ? 32 : 37, active: active),
              gap,
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    txt(f['name']),
                    if (!detail) ...[
                      const SizedBox(height: 3),
                      txt('$sourceName  ·  ${when(f['at'])}', size: 12, c: sub),
                    ],
                  ],
                ),
              ),
              if (detail) ...[
                SizedBox(width: 142, child: _metadata(sourceName)),
                SizedBox(width: 156, child: _metadata(when(f['at']))),
              ],
              if (room >= 470)
                SizedBox(
                  width: 94,
                  child: _metadata(bytes(f['size']), right: true),
                ),
              if (showFolder)
                iconBtn(I.folderOpen, '打开所在文件夹', locate, small: wide)
              else
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Icon(I.chevronRight, size: 16, color: sub),
                ),
            ],
          ),
        ),
        () => preview(f),
        hover: adaptive(0xffeff5fd, 0xff1c2b40),
        radius: 7,
      );
    },
  );

  Widget recents() {
    final groups = <String, List<J>>{};
    final today = DateTime.now();
    final yesterday = DateTime(today.year, today.month, today.day - 1);
    for (final f in recent) {
      if (!f['name'].toString().toLowerCase().contains(query) &&
          !(f['source'] ?? '').toString().toLowerCase().contains(query)) {
        continue;
      }
      final stamp = f['at'] as int?;
      final date = stamp == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(stamp);
      final title = date == null
          ? '更早'
          : DateUtilsLocal.same(date, today)
          ? '今天'
          : DateUtilsLocal.same(date, yesterday)
          ? '昨天'
          : '${date.year} 年 ${date.month} 月 ${date.day} 日';
      (groups[title] ??= []).add(f);
    }
    return Column(
      children: [
        if (!wide) ...[searchBox('搜索文件或来源设备'), gap],
        Expanded(
          child: groups.isEmpty
              ? _panelEmpty(
                  I.history,
                  query.isEmpty ? '没有查看记录' : '没有匹配的记录',
                  query.isEmpty ? '打开过的文件会按查看日期显示在这里。' : '检查文件名或来源设备的名称。',
                  action: query.isEmpty
                      ? button(
                          I.folderOpen,
                          '浏览文件',
                          () => go('files'),
                          compact: wide,
                        )
                      : _clearSearch(),
                )
              : ListView(
                  padding: const EdgeInsets.only(bottom: 16),
                  children: [
                    for (final entry in groups.entries) ...[
                      _listSection(entry.key, entry.value.length),
                      Container(
                        decoration: box(color: sheetTone, r: 12),
                        padding: const EdgeInsets.all(4),
                        child: Column(
                          children: [
                            for (final item in entry.value)
                              recentRow(item, historyView: true),
                          ],
                        ),
                      ),
                      space,
                    ],
                  ],
                ),
        ),
      ],
    );
  }

  Widget _listSection(String title, int count) => Padding(
    padding: const EdgeInsets.only(top: 2, bottom: 10),
    child: Row(
      children: [
        txt(title, bold: true, size: 15),
        gap,
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: box(r: 6, color: canvasTone, border: paperMode),
          child: txt('$count', size: 12, c: sub, bold: true),
        ),
      ],
    ),
  );

  Widget transfers() {
    if (tasks.isEmpty && offers.isEmpty) {
      return _panelEmpty(
        I.arrowDownUp,
        '暂无传输',
        '这里会显示接收请求、发送和下载进度。',
        action: button(I.send, '发送文件', quickSend, primary: true, compact: wide),
      );
    }
    return ListView(
      padding: const EdgeInsets.only(bottom: 18),
      children: [
        if (offers.isNotEmpty) ...[
          _listSection('待接收', offers.length),
          for (final o in offers) _offerCard(o),
          gap,
        ],
        if (tasks.isNotEmpty) ...[
          _listSection('传输列表', tasks.length),
          ..._transferRows(),
        ],
      ],
    );
  }

  Widget _offerCard(J o) => LayoutBuilder(
    builder: (context, bounds) {
      final inline = bounds.maxWidth >= 550;
      final item = Row(
        children: [
          FileArt(o, size: 40),
          gap,
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                txt(o['name'], bold: true),
                tiny,
                txt(
                  '来自 ${_transferPeer(o['from'])}  ·  ${o['dir'] == true ? '文件夹' : bytes(o['size'])}',
                  size: 12,
                  c: sub,
                  lines: 2,
                ),
              ],
            ),
          ),
        ],
      );
      final actions = Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          for (final accept in [false, true]) ...[
            if (accept) gap,
            Flexible(
              child: button(
                accept ? I.download : I.x,
                accept ? '接收' : '拒绝',
                () {
                  final args = {'offer': o['offer'], 'accept': accept};
                  if (accept && o['chat'] != true) {
                    _copyWithConflicts('answer', args);
                  } else {
                    run('answer', args);
                  }
                },
                primary: accept,
                compact: wide,
              ),
            ),
          ],
        ],
      );
      return Container(
        margin: const EdgeInsets.only(bottom: 10),
        decoration: box(
          color: paperMode ? sheetTone : adaptive(0xfff2f7ff, 0xff192a41),
        ),
        padding: const EdgeInsets.all(14),
        child: inline
            ? Row(
                children: [
                  Expanded(child: item),
                  gap,
                  SizedBox(width: 220, child: actions),
                ],
              )
            : Column(children: [item, gap, actions]),
      );
    },
  );

  Iterable<Widget> _transferRows() sync* {
    // Keep newest-first insertion order even when other transfers are interleaved.
    final groups = <(bool, String), List<J>>{};
    for (final task in tasks) {
      final batch = task['batch'];
      final grouped =
          (task['outgoing'] == true || task['drop'] == true) &&
          batch is String &&
          batch.isNotEmpty;
      final id = grouped ? batch : task['key'] as String;
      (groups[(grouped, id)] ??= []).add(task);
    }
    for (final entry in groups.entries) {
      final group = entry.value;
      if (!entry.key.$1 || group.length == 1) {
        yield Builder(builder: (_) => _taskRow(group.first));
        continue;
      }
      final batch = entry.key.$2;
      final targets = <String, List<J>>{};
      for (final task in group) {
        (targets[task['to'] as String] ??= []).add(task);
      }
      yield Builder(builder: (_) => _batchTitle(group, targets.length));
      for (final target in targets.entries) {
        final key = (batch, target.key);
        yield Builder(
          key: ValueKey(key),
          builder: (_) => _targetRow(key, target.value),
        );
        if (target.value.length > 1 && _expandedTransfers.contains(key)) {
          for (final file in target.value) {
            yield Builder(
              key: ValueKey(file['key']),
              builder: (_) => _taskRow(file, compact: true),
            );
          }
        }
      }
      yield gap;
    }
  }

  Widget _batchTitle(List<J> group, int recipients) {
    final first = group.first;
    final drop = first['drop'] == true;
    final count = drop
        ? group.length
        : group
              .map((task) => task['sharedRef'] ?? task['path'] ?? task['name'])
              .toSet()
              .length;
    final action = drop
        ? '从${first['external'] == true ? '资源管理器' : '「${_dropSource(first)}」'}复制 $count 项'
        : '${recipients > 1 ? '群发' : '发送'} $count 项至 $recipients 台设备';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        children: [
          FileArt(first),
          gap,
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                txt(first['name'], bold: true),
                tiny,
                txt(
                  '$action  ·  ${when(first['at'])}',
                  c: sub,
                  size: 12,
                  lines: 2,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _transferPeer(String id) {
    final name = device(id)?['name'] as String?;
    if (name != null &&
        !devices.any((d) => d['id'] != id && d['name'] == name)) {
      return name;
    }
    // Identical phone models often keep their default device names.
    final fingerprint = id.length < 12 ? id : shortId(id);
    return '$fingerprint · ${name ?? '未知设备'}';
  }

  String _dropSource(J task) =>
      task['external'] == true ? '资源管理器' : _transferPeer(task['from']);

  String _dropDestination(J task) {
    final String path = task['folder'] ?? '';
    return '${_transferPeer(task['to'])} / ${path.isEmpty ? '共享目录' : path}';
  }

  Widget _openDropFolder(J task) {
    final String id = task['to'];
    final online = id == me['id'] || device(id)?['online'] == true;
    return iconBtn(
      I.folderOpen,
      online ? '打开目标目录' : '目标设备离线',
      online ? () => go('files', id: id, path: task['folder'] ?? '') : null,
    );
  }

  Widget _targetRow((String, String) key, List<J> files) {
    final peer = device(key.$2);
    final drop = files.first['drop'] == true;
    final name = drop ? _dropDestination(files.first) : _transferPeer(key.$2);
    final expanded = _expandedTransfers.contains(key);
    final summary = _TransferStats(files);
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
      child: Row(
        children: [
          Icon(
            isMobilePlatform(peer?['platform']) ? I.smartphone : I.monitor,
            size: 22,
            color: paperMode ? ink : blue,
          ),
          gap,
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(child: txt(name, bold: true, lines: 2)),
                    if (files.length > 1) ...[
                      tiny,
                      Icon(
                        expanded ? I.chevronDown : I.chevronRight,
                        size: 16,
                        color: sub,
                      ),
                    ],
                  ],
                ),
                ..._progressDetails(summary, files),
              ],
            ),
          ),
        ],
      ),
    );
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: box(color: sheetTone),
      child: Row(
        children: [
          Expanded(
            child: files.length == 1
                ? content
                : Hit(
                    content,
                    () => updateUI(() {
                      if (!_expandedTransfers.remove(key)) {
                        _expandedTransfers.add(key);
                      }
                    }),
                    hint: '${expanded ? '收起' : '展开'} $name 的文件',
                  ),
          ),
          if (files.any(_canCancel)) _cancelButton(files, name, target: true),
          if (drop && files.any((t) => t['state'] == 'complete'))
            _openDropFolder(files.first),
        ],
      ),
    );
  }

  Widget _taskRow(J task, {bool compact = false}) {
    final sending = task['outgoing'] == true || task['to'] != me['id'];
    final drop = task['drop'] == true;
    final name = drop
        ? _dropDestination(task)
        : _transferPeer(sending ? task['to'] : task['from']);
    final route = drop
        ? '${_dropSource(task)} → $name'
        : '${sending ? '发送至' : '来自'} $name';
    final summary = _TransferStats([task]);
    return Container(
      margin: EdgeInsets.only(left: compact ? 20 : 0, bottom: 8),
      padding: EdgeInsets.fromLTRB(compact ? 10 : 14, 12, 8, 12),
      decoration: box(
        color: compact ? canvasTone : sheetTone,
        r: 10,
        border: !compact || paperMode,
      ),
      child: LayoutBuilder(
        builder: (context, bounds) {
          final pairedColumns = bounds.maxWidth >= 615;
          final progress = _progressDetails(summary, [task]);
          return Row(
            children: [
              FileArt(
                task,
                size: compact ? 30 : 40,
                progress: summary.active ? summary.fraction : null,
              ),
              gap,
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    txt(task['name'], bold: true),
                    if (!compact) ...[
                      tiny,
                      Row(
                        children: [
                          Icon(
                            drop
                                ? I.copy
                                : sending
                                ? I.arrowUpRight
                                : I.arrowDownLeft,
                            size: 15,
                            color: sub,
                          ),
                          tiny,
                          Expanded(
                            child: txt(
                              '$route  ·  ${when(task['at'])}',
                              size: 12,
                              c: sub,
                              lines: 2,
                            ),
                          ),
                        ],
                      ),
                    ],
                    if (!pairedColumns) ...progress,
                  ],
                ),
              ),
              if (pairedColumns) ...[
                space,
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: progress,
                  ),
                ),
                gap,
              ],
              if (_canCancel(task))
                _cancelButton([task], name)
              else if (summary.complete && drop && !compact)
                _openDropFolder(task)
              else if (summary.complete && !sending && task['chat'] == true)
                iconBtn(
                  I.eye,
                  '打开聊天附件',
                  () => previewAttachment(task['from'], task['receipt']),
                )
              else if (summary.complete && !sending && !drop)
                iconBtn(
                  I.folderOpen,
                  '打开目录',
                  () => go('files', path: task['folder'] ?? ''),
                )
              else if (pairedColumns)
                const SizedBox(width: 48),
            ],
          );
        },
      ),
    );
  }

  List<Widget> _progressDetails(_TransferStats stats, List<J> files) {
    final pending = files.any((file) => _pendingCancels.contains(file['key']));
    final error = files.length == 1 && files.first['state'] == 'error'
        ? files.first['error'] as String?
        : null;
    final symbol = stats.complete
        ? I.circleCheck
        : stats.paused
        ? I.refreshCw
        : stats.states.containsKey('error')
        ? I.triangleAlert
        : stats.active
        ? I.arrowDownUp
        : I.clock;
    return [
      tiny,
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(symbol, size: 15, color: paperMode ? ink : stats.color),
          ),
          tiny,
          Expanded(
            child: Text(
              [
                if (pending) '正在取消' else stats.status,
                if (!pending && stats.states.containsKey('offline')) '上线后自动发送',
                if (!pending && stats.paused) '连接后自动续传',
                ?error,
              ].join(' · '),
              style: style(12, stats.color, FontWeight.w500),
            ),
          ),
        ],
      ),
      tiny,
      Text(stats.progress, style: style(12, sub)),
      if (stats.active && !stats.unknown && stats.total > 0) ...[
        const SizedBox(height: 7),
        bar(stats.fraction),
      ],
    ];
  }

  Widget _cancelButton(List<J> files, String peer, {bool target = false}) {
    final pending = files.any((file) => _pendingCancels.contains(file['key']));
    return iconBtn(
      I.x,
      target ? '取消发送至 $peer' : '取消传输',
      pending ? null : () => _cancelTransfers(files, peer),
    );
  }

  Future<void> _cancelTransfers(List<J> files, String peer) async {
    final keys = {
      for (final task in files)
        if (_canCancel(task)) task['key'] as String,
    };
    if (keys.length > 1 &&
        !await confirm('取消发送', '将取消发往 $peer 的 ${keys.length} 项传输，已完成的文件会保留。')) {
      return;
    }
    if (!mounted) return;
    // A file may have finished while the confirmation dialog was open.
    keys.retainAll(
      tasks.where(_canCancel).map((task) => task['key'] as String),
    );
    keys.removeAll(_pendingCancels);
    if (keys.isEmpty) return;
    updateUI(() => _pendingCancels.addAll(keys));
    final call = widget.call;
    int failed = 0;
    try {
      for (final key in keys) {
        try {
          await call('cancel', {'key': key});
        } catch (_) {
          failed++;
        }
      }
      if (busy) await _polling?.future;
      if (mounted) await poll();
    } finally {
      if (mounted) updateUI(() => _pendingCancels.removeAll(keys));
    }
    if (failed > 0) info('有 $failed 项传输未能取消，请检查连接后重试');
  }
}
