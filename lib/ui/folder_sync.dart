part of '../main.dart';

typedef _SyncLocation = ({String path, String scope});

String _syncPath(String path) => path.isEmpty ? '共享根目录' : path;
String _syncMode(String mode) => switch (mode) {
  'push' => '仅发送',
  'pull' => '仅接收',
  _ => '双向同步',
};
IconData _syncArrow(String mode) => switch (mode) {
  'push' => I.arrowRight,
  'pull' => I.arrowLeft,
  _ => I.arrowRightLeft,
};

extension _FolderSync on _Workspace {
  List<J> get _syncJobs => List<J>.from(state['syncJobs'] ?? const []);
  int get _conflictCount => _syncJobs.fold(
    0,
    (n, job) => n + (job['conflicts'] as List? ?? const []).length,
  );
  String _syncName(J d) => '${d['name']}${_suffix(d)}';

  Widget _syncPage() {
    final jobs = _syncJobs;
    final hasPeer = online.any((d) => d['paired'] == true);
    if (jobs.isEmpty) {
      return Center(
        child: SingleChildScrollView(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 410),
            child: empty(
              I.folderSync,
              '让两个文件夹保持同步',
              '选择本机和另一台设备的文件夹，自动同步其中的文件和子目录。断线后会在重连时补齐变更。\n\n只需在一端创建任务。同步时请保持手机应用在前台。',
              action: hasPeer
                  ? button(
                      I.folderPlus,
                      '选择同步文件夹',
                      () => _newSync(),
                      primary: true,
                    )
                  : button(
                      I.monitorSmartphone,
                      '连接设备',
                      () => go('devices'),
                      primary: true,
                    ),
            ),
          ),
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 24),
      itemCount: jobs.length + 1,
      itemBuilder: (ctx, i) => i == jobs.length
          ? Text('任务由创建端管理。请保持手机应用在前台，重连后会自动补齐变更。', style: style(13, sub))
          : _syncCard(jobs[i]),
    );
  }

  Widget _syncCard(J job) {
    final String id = job['id'], mode = job['mode'];
    final peer = device(job['peer']);
    final name = peer == null ? job['peerName'] as String : _syncName(peer);
    final paused = job['paused'] == true;
    final busy = _pendingSync.contains(id);
    final status = paused ? 'paused' : job['status'];
    final conflicts = List<J>.from(job['conflicts'] ?? const []);
    final int last = job['lastSync'] ?? 0,
        total = job['total'] ?? 0,
        done = job['done'] ?? 0;
    final int currentSize = job['fileSize'] ?? 0,
        transferred = job['fileBytes'] ?? 0,
        resumed = job['resumedAt'] ?? 0;
    final fraction = currentSize > 0
        ? (transferred / currentSize).clamp(0.0, 1.0)
        : 0.0;
    final (label, tint) = switch (status) {
      'scanning' => ('正在检查', blue),
      'syncing' => ('同步中', blue),
      'offline' => ('等待重连', sub),
      'conflict' => ('有冲突', red),
      'paused' => ('已暂停', sub),
      'error' => ('同步异常', red),
      _ => last > 0 ? ('已同步', green) : ('等待同步', sub),
    };
    final syncing = status == 'syncing' || status == 'scanning';

    Future<void> change(String op, [J args = const {}]) async {
      if (!_pendingSync.add(id)) return;
      updateUI(() {});
      try {
        await run(op, {'id': id, ...args});
      } finally {
        updateUI(() => _pendingSync.remove(id));
      }
    }

    Future<void> remove() async {
      if (await confirm(
            '解除同步',
            '停止同步「${_syncPath(job['localPath'])}」和 $name 的「${_syncPath(job['remotePath'])}」。双方已有文件都会保留。',
          ) &&
          mounted) {
        await change('syncRemove');
      }
    }

    Widget path(bool mine) {
      final String p = mine ? job['localPath'] : job['remotePath'];
      final enabled = (mine || peer?['online'] == true) && status != 'error';
      return Hit(
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
          child: Row(
            children: [
              FileArt({'name': '', 'dir': true}, size: 32),
              gap,
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    txt(mine ? '本机 · ${me['name']}' : name, c: sub, size: 12),
                    txt(_syncPath(p), bold: true, lines: 3),
                  ],
                ),
              ),
            ],
          ),
        ),
        enabled
            ? () => go('files', id: mine ? me['id'] : job['peer'], path: p)
            : null,
        hint: enabled ? (mine ? '打开本机同步目录' : '打开对方同步目录') : null,
      );
    }

    return Container(
      key: ValueKey('sync-$id'),
      margin: const EdgeInsets.only(bottom: 14),
      decoration: box(color: sheetTone),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(
              left: 14,
              right: 4,
              top: 4,
              bottom: 4,
            ),
            child: Row(
              children: [
                Icon(I.folderSync, size: 18, color: blue),
                tiny,
                Expanded(child: txt(_syncMode(mode), bold: true)),
                DecoratedBox(
                  decoration: box(
                    color: tint.withValues(alpha: .1),
                    border: paperMode,
                    r: 7,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    child: txt(label, c: tint, size: 12, bold: true),
                  ),
                ),
                tiny,
                iconBtn(I.unlink, '解除同步', busy ? null : remove, small: wide),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                DecoratedBox(
                  decoration: box(color: canvasTone, border: paperMode, r: 9),
                  child: LayoutBuilder(
                    builder: (ctx, bounds) {
                      final vertical =
                          bounds.maxWidth <
                          MediaQuery.textScalerOf(ctx).scale(460);
                      final icon = Icon(
                        _syncArrow(mode),
                        color: blue,
                        size: 20,
                      );
                      if (vertical) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            path(true),
                            Padding(
                              padding: const EdgeInsets.only(left: 15),
                              child: RotatedBox(quarterTurns: 1, child: icon),
                            ),
                            path(false),
                          ],
                        );
                      }
                      return Row(
                        children: [
                          Expanded(child: path(true)),
                          gap,
                          icon,
                          gap,
                          Expanded(child: path(false)),
                        ],
                      );
                    },
                  ),
                ),
                gap,
                if (status == 'syncing' && total > 0) ...[
                  if (job['currentPath'] case final String path) ...[
                    txt(path, size: 13, bold: true),
                    if (currentSize > 0) ...[
                      tiny,
                      Wrap(
                        spacing: 12,
                        children: [
                          txt(
                            '${bytes(transferred)} / ${bytes(currentSize)}',
                            c: sub,
                            size: 12,
                          ),
                          if (transferred >= currentSize)
                            txt('正在校验', c: blue, size: 12)
                          else if (resumed > 0)
                            txt('从 ${bytes(resumed)} 续传', c: blue, size: 12),
                        ],
                      ),
                    ],
                    tiny,
                  ],
                  Row(
                    children: [
                      Expanded(child: bar((done + fraction) / total)),
                      gap,
                      txt('$done / $total 项', size: 12, c: blue),
                    ],
                  ),
                  gap,
                ],
                if (status == 'error' && job['error'] is String) ...[
                  Text(job['error'], style: style(13, red)),
                  gap,
                ],
                if (conflicts.isNotEmpty) ...[
                  DecoratedBox(
                    decoration: box(
                      color: red.withValues(alpha: .08),
                      border: paperMode,
                      r: 9,
                    ),
                    child: tile(
                      I.fileWarning,
                      '${conflicts.length} 个冲突待处理',
                      conflicts.first['path'],
                      busy || paused
                          ? null
                          : () async {
                              final conflict = await _chooseConflict(conflicts);
                              if (conflict == null || !mounted) return;
                              final decision = await _syncDecision(
                                mode,
                                name,
                                conflict,
                              );
                              if (decision != null && mounted) {
                                await change('syncResolve', {
                                  'path': conflict['path'],
                                  'token': conflict['token'],
                                  'choice': decision,
                                });
                              }
                            },
                      color: red,
                      end: paused ? txt('请先继续', size: 12, c: sub) : null,
                    ),
                  ),
                  gap,
                ],
                Wrap(
                  spacing: 14,
                  runSpacing: 4,
                  children: [
                    txt(
                      last > 0 ? '上次同步 ${when(last)}' : '尚未完成首次同步',
                      c: sub,
                      size: 12,
                    ),
                    txt('已复制 ${job['copied'] ?? 0} 个文件', size: 12, c: sub),
                    txt(
                      job['deletes'] == true
                          ? '已移入回收站 ${job['deleted'] ?? 0} 项'
                          : '不同步删除',
                      size: 12,
                      c: sub,
                    ),
                  ],
                ),
              ],
            ),
          ),
          line,
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(
              children: [
                _syncAction(
                  paused ? I.play : I.pause,
                  paused ? '继续同步' : '暂停同步',
                  busy ? null : () => change('syncPause', {'paused': !paused}),
                ),
                _syncAction(
                  I.refreshCw,
                  '立即同步',
                  paused || syncing || busy ? null : () => change('syncNow'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _syncAction(IconData icon, String label, VoidCallback? action) {
    final color = action == null ? sub : blue;
    return Expanded(
      child: Hit(
        SizedBox(
          height: wide ? 38 : 48,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 16, color: color),
              tiny,
              Flexible(child: txt(label, c: color, size: 13, bold: true)),
            ],
          ),
        ),
        action,
      ),
    );
  }

  Future<J?> _chooseConflict(List<J> conflicts) async {
    if (conflicts.length == 1) return conflicts.single;
    return popup<J>(
      '选择冲突项',
      (ctx, _) => SizedBox(
        height: MediaQuery.sizeOf(ctx).height * .44,
        child: ListView.builder(
          itemCount: conflicts.length,
          itemBuilder: (_, index) {
            final conflict = conflicts[index];
            return tile(
              I.fileWarning,
              conflict['path'],
              conflict['reason'],
              () => Navigator.pop(ctx, conflict),
              color: red,
            );
          },
        ),
      ),
    );
  }

  Future<String?> _syncDecision(String mode, String name, J conflict) {
    final manual = conflict['manual'] == true;
    final canKeep = conflict['canKeepBoth'] == true;
    String? choice = manual
        ? null
        : canKeep
        ? 'both'
        : null;
    Widget version(String title, J? item) => Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          txt(title, c: sub, size: 12, lines: 2),
          tiny,
          txt(
            item == null
                ? '已删除'
                : item['dir'] == true
                ? '文件夹'
                : bytes(item['size']),
            bold: true,
          ),
          if (item != null) ...[
            txt(when(item['time']), size: 12, c: sub, lines: 2),
            if (item['hash'] case String hash when hash.length >= 8)
              txt(
                'SHA-256 · ${hash.substring(0, 8)}',
                size: 11,
                c: sub,
                lines: 2,
              ),
          ],
        ],
      ),
    );
    return popup<String>(
      '处理同步冲突',
      (ctx, update) {
        Widget option(String key, String label, String note) => tile(
          choice == key ? I.circleCheck : I.circle,
          label,
          note,
          () => update(() => choice = key),
          color: choice == key ? blue : sub,
          end: const SizedBox.shrink(),
        );
        Widget use(bool mine) {
          final key = mine ? 'local' : 'remote';
          final side = mine ? '本机' : '对方';
          final other = mine ? '对方' : '本机';
          final deletion = conflict[key] == null;
          return option(
            key,
            deletion ? '采用$side的删除操作' : '采用$side版本',
            deletion ? '将$other的项目移入回收站' : '将$side版本同步到$other，替换已有内容。',
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(conflict['path'], style: style(15, ink, FontWeight.w600)),
            tiny,
            Text(conflict['reason'], style: style(13, red)),
            gap,
            Container(
              decoration: box(color: canvasTone),
              padding: const EdgeInsets.all(12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  version('本机', conflict['local']),
                  gap,
                  version(name, conflict['remote']),
                ],
              ),
            ),
            gap,
            if (manual)
              Text('请先在文件管理中整理重名项或手动改名，再回到任务点击「立即同步」。', style: style(14))
            else ...[
              if (canKeep)
                option(
                  'both',
                  '保留两份',
                  mode == 'both'
                      ? '将其中一份另存为副本，两台设备都保留两个版本。'
                      : '在接收端另存原有版本，再同步来源文件。',
                ),
              if (mode != 'pull') use(true),
              if (mode != 'push') use(false),
              option('ignore', '各自保留', '这次不做修改，文件再次变化后重新检查。'),
            ],
          ],
        );
      },
      footer: (ctx, _) => manual
          ? _primary(I.check, '知道了', () => Navigator.pop(ctx))
          : _primary(
              I.check,
              '应用选择',
              choice == null ? null : () => Navigator.pop(ctx, choice),
            ),
    );
  }

  Future<String?> _syncPeer() => popup<String>('选择同步设备', (ctx, _) {
    final choices = pairedDevices;
    return Column(
      children: [
        for (final d in choices)
          tile(
            isDesktopPlatform(d['platform']) ? I.monitor : I.smartphone,
            _syncName(d),
            d['online'] != true
                ? '离线'
                : d['stats']?['folderSync'] != true
                ? '请将对端升级至支持文件夹同步的版本'
                : d['stats']?['writable'] == true
                ? '已连接 · 可读写'
                : '已连接 · 只读',
            d['online'] == true && d['stats']?['folderSync'] == true
                ? () => Navigator.pop(ctx, d['id'])
                : null,
          ),
        if (choices.isEmpty || !choices.any((d) => d['online'] == true))
          Text('请先在「我的设备」配对并连接设备。手机需要保持应用在前台。', style: style(14, sub)),
      ],
    );
  }, watchDevices: true);

  Future<String?> _syncFolder(J owner, String scope, String start) {
    final mine = owner['self'] == true;
    final id = owner['id'];
    var path = start;
    var creating = false;
    String? failure;
    Future<List<J>> load() async {
      final reply = await widget.call('list', {
        'device': id,
        'path': path,
        'shareId': scope,
      });
      return List<J>.from(
        reply['entries'],
      ).where((f) => f['dir'] == true).toList()..sort(
        (a, b) => (a['name'] as String).toLowerCase().compareTo(
          (b['name'] as String).toLowerCase(),
        ),
      );
    }

    Future<List<J>>? folders;
    return popup<String>(mine ? '选择本机文件夹' : '选择对方文件夹', (ctx, update) {
      void change(String next) => update(() {
        path = next;
        failure = null;
        folders = null;
      });
      void up() {
        final i = path.lastIndexOf('/');
        change(i < 0 ? '' : path.substring(0, i));
      }

      Future<void> mkdir() async {
        final value = await input('新建文件夹', '文件夹名称');
        if (!ctx.mounted || value == null) return;
        final dest = path.isEmpty ? value : '$path/$value';
        update(() => creating = true);
        try {
          await widget.call('change', {
            'device': id,
            'shareId': scope,
            'action': 'mkdir',
            'path': dest,
          });
          if (ctx.mounted) change(dest);
        } catch (e) {
          failure = errorText(e);
        } finally {
          if (ctx.mounted) update(() => creating = false);
        }
      }

      return PopScope(
        canPop: path.isEmpty,
        onPopInvokedWithResult: (popped, _) {
          if (!popped && !creating) up();
        },
        child: FutureBuilder<List<J>>(
          future: folders ??= load(),
          builder: (ctx, snapshot) {
            final loading = snapshot.connectionState != ConnectionState.done;
            final items = snapshot.data ?? [];
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    iconBtn(
                      I.arrowUp,
                      '上级目录',
                      creating || path.isEmpty ? null : up,
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          txt(_syncName(owner), size: 12, c: sub),
                          txt(_syncPath(path), bold: true, lines: 3),
                        ],
                      ),
                    ),
                    if (mine || owner['stats']?['writable'] == true)
                      iconBtn(
                        I.folderPlus,
                        '新建文件夹',
                        creating || loading || snapshot.hasError ? null : mkdir,
                      ),
                    iconBtn(
                      I.refreshCw,
                      '刷新目录',
                      creating ? null : () => change(path),
                    ),
                  ],
                ),
                line,
                SizedBox(
                  height: (MediaQuery.sizeOf(ctx).height * .4).clamp(
                    105.0,
                    330.0,
                  ),
                  child: loading || creating
                      ? Center(
                          child: CupertinoActivityIndicator(
                            animating: !reduceMotion,
                          ),
                        )
                      : snapshot.hasError
                      ? Center(
                          child: Text(
                            errorText(snapshot.error!),
                            style: style(13, red),
                          ),
                        )
                      : items.isEmpty
                      ? Center(child: txt('没有子文件夹，可选择当前目录', size: 13, c: sub))
                      : ListView.builder(
                          key: ValueKey(path),
                          itemCount: items.length,
                          itemBuilder: (_, i) => tile(
                            I.folder,
                            items[i]['name'],
                            null,
                            () => change(items[i]['path']),
                          ),
                        ),
                ),
                line,
                if (failure != null) Text(failure!, style: style(13, red)),
                gap,
                _primary(
                  I.folderCheck,
                  '选择当前目录',
                  creating || loading || snapshot.hasError
                      ? null
                      : () => Navigator.pop(ctx, path),
                ),
              ],
            );
          },
        ),
      );
    });
  }

  // Keep a selected folder tied to the exact share that was browsed. A
  // picker that outlives a root change must not target the same relative path
  // in the replacement share.
  Future<void> _newSync() async {
    final host = _host;
    final others = online.where((d) => d['paired'] == true);
    String? peerId = !local
        ? here.device
        : others.length == 1
        ? others.single['id']
        : null;
    _SyncLocation? localChoice, remoteChoice;
    if (page == 'files') {
      final other = _splitVisible ? (_isRight ? host : _right) : null;
      for (final pane in [
        this,
        if (other != null && other.local != local) other,
      ]) {
        final location = pane.here, scope = _scopeOf(location.device);
        if (scope == null) continue;
        final choice = (path: location.path, scope: scope);
        if (pane.local) {
          localChoice = choice;
        } else {
          peerId = location.device;
          remoteChoice = choice;
        }
      }
    }
    var mode = 'both', deletes = false, submitting = false;
    String? failure;
    String? problem() {
      if (peerId == null) return '请先选择一台已连接的设备。';
      final peer = host.device(peerId);
      if (peer?['paired'] != true || peer?['online'] != true) {
        return '请在对方设备上打开应用并保持连接。';
      }
      if (peer?['stats']?['folderSync'] != true) return '请将对方客户端更新至支持文件夹同步的版本。';
      if (localChoice != null && localChoice!.scope != _scopeOf(me['id']) ||
          remoteChoice != null && remoteChoice!.scope != _scopeOf(peerId!)) {
        return '共享目录已更换，请重新选择文件夹。';
      }
      if (mode != 'pull' && peer?['stats']?['writable'] != true) {
        return '对方只允许读取。可选择「仅接收」，或在对方的设备详情中开启「允许对方管理本机文件」。';
      }
      return null;
    }

    Future<void> create(BuildContext ctx, StateSetter update) async {
      if (submitting ||
          problem() != null ||
          localChoice == null ||
          remoteChoice == null) {
        return;
      }
      update(() {
        submitting = true;
        failure = null;
      });
      try {
        await widget.call('syncCreate', {
          'peer': peerId,
          'mode': mode,
          'deletes': deletes,
          'localPath': localChoice!.path,
          'remotePath': remoteChoice!.path,
          'shareId': localChoice!.scope,
          'peerShare': remoteChoice!.scope,
        });
        if (ctx.mounted && ModalRoute.of(ctx)?.isCurrent == true) {
          Navigator.pop(ctx, true);
        }
        if (host.mounted) await host.poll();
      } catch (e) {
        if (ctx.mounted) {
          update(() {
            failure = errorText(e);
            submitting = false;
          });
        } else {
          host.info(errorText(e));
        }
      }
    }

    final created = await popup<bool>(
      '新建文件夹同步',
      (ctx, update) {
        final peer = host.device(peerId);
        void edit(VoidCallback change) => update(() {
          change();
          failure = null;
        });
        Future<void> choosePeer() async {
          final next = await _syncPeer();
          if (ctx.mounted && next != null && next != peerId) {
            edit(() {
              peerId = next;
              remoteChoice = null;
            });
          }
        }

        Widget folder(bool mine) {
          final option = mine ? localChoice : remoteChoice;
          final owner = mine ? me : peer;
          final scope = owner == null ? null : _scopeOf(owner['id']);
          final stale = option != null && option.scope != scope;
          final enabled =
              !submitting &&
              scope != null &&
              owner != null &&
              (mine ||
                  owner['online'] == true &&
                      owner['stats']?['folderSync'] == true);
          Future<void> choose() async {
            final path = await _syncFolder(
              owner!,
              scope!,
              stale ? '' : option?.path ?? '',
            );
            if (path == null || !ctx.mounted) return;
            edit(() {
              final choice = (path: path, scope: scope);
              if (mine) {
                localChoice = choice;
              } else {
                remoteChoice = choice;
              }
            });
          }

          return tile(
            mine ? I.folderClosed : I.folderOpen,
            mine ? '本机文件夹' : '对方文件夹',
            option == null
                ? '选择文件夹'
                : stale
                ? '请重新选择'
                : _syncPath(option.path),
            enabled ? choose : null,
            color: enabled ? blue : sub,
          );
        }

        Widget direction(String value) {
          final selected = mode == value;
          return Expanded(
            child: Hit(
              Container(
                alignment: Alignment.center,
                constraints: const BoxConstraints(minHeight: 46),
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
                decoration: selected
                    ? box(
                        color: paperMode ? ink : actionFill,
                        border: false,
                        r: 8,
                      )
                    : null,
                child: txt(
                  _syncMode(value),
                  size: 13,
                  bold: true,
                  c: selected ? onAccent : sub,
                  lines: 2,
                ),
              ),
              submitting ? null : () => edit(() => mode = value),
            ),
          );
        }

        final warning = problem();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            tile(
              I.monitorSmartphone,
              '同步设备',
              peer == null ? '选择已配对设备' : _syncName(peer),
              submitting ? null : choosePeer,
            ),
            line,
            folder(true),
            line,
            folder(false),
            gap,
            Container(
              decoration: box(color: canvasTone, border: paperMode, r: 10),
              padding: const EdgeInsets.all(3),
              child: Row(
                children: [
                  for (final value in ['both', 'push', 'pull'])
                    direction(value),
                ],
              ),
            ),
            gap,
            Text(switch (mode) {
              'push' => '本机 → 对方。只把本机的变更发送到对方。',
              'pull' => '对方 → 本机。只把对方的变更接收到本机。',
              _ => '两端都会同步新增和修改的内容，出现冲突时由你选择保留的版本。',
            }, style: style(13, sub)),
            gap,
            toggle(
              I.trash2,
              '同步删除',
              deletes ? '来源删除已同步的项目时，另一端的对应项目会移入回收站。' : '删除文件时，保留另一端的副本。',
              deletes,
              (v) {
                if (!submitting) edit(() => deletes = v);
              },
            ),
            if (localChoice?.path == '' || remoteChoice?.path == '') ...[
              tiny,
              Text('选择共享根目录将包含该目录下的全部文件和子目录。', style: style(13, sub)),
            ],
            if (warning != null) ...[
              tiny,
              Text(warning, style: style(13, peerId == null ? sub : red)),
            ],
          ],
        );
      },
      footer: (ctx, update) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (failure != null) ...[Text(failure!, style: style(13, red)), gap],
          _primary(
            I.folderSync,
            submitting ? '正在创建…' : '开始同步',
            submitting ||
                    localChoice == null ||
                    remoteChoice == null ||
                    problem() != null
                ? null
                : () => create(ctx, update),
          ),
        ],
      ),
      watchDevices: true,
    );
    if (created == true && host.mounted && host.page != 'folderSync') {
      host.go('folderSync');
    }
  }
}
