part of 'desk.dart';

const _directoryGone = '目录已移动、删除或没有访问权限，请返回上级目录';

extension _DirectoryBrowsing on Desk {
  Future<Json> _readDirectory(Json args) async {
    final path = args['path'];
    if (path is! String) throw const FormatException('目录无效');
    _checkScope(args['shareId']);
    if (!active || _stopping) throw const FormatException('设备连接已暂停');
    final current = share;
    final result = await _directories.read(
      current,
      path,
      args['cursor'],
      force: args['force'] == true,
    );
    if (share != current) throw const FormatException('共享目录已更换，请刷新');
    if (!active || _stopping) throw const FormatException('设备连接已暂停');
    return {...result, 'shareId': settings['shareId']};
  }

  Future<Json> _browse(
    String device,
    String path,
    Json a, {
    bool delta = false,
  }) async {
    final scope = a['shareId'] ?? _scope(device);
    final request = <String, dynamic>{
      'path': path,
      'watch': true,
      if (delta) 'cursor': a['cursor'],
      if (a['force'] == true) 'force': true,
      'shareId': ?scope,
    };
    if (device == id) return _readDirectory(request);
    // Reuse the authenticated list endpoint. A legacy peer ignores watch
    // and supplies its usual entries without a cursor.
    final response = await remote(device, 'list', request);
    if (!active || !trusted.containsKey(device)) {
      throw const FormatException('设备连接已暂停');
    }
    final returned = response['shareId'];
    if (scope != null && returned != null && scope != returned) {
      throw const FormatException('共享目录已更换，请刷新');
    }
    if (_scope(device) != null) _checkScope(scope, device);
    String directChild(String item) {
      if (joinPath(path, item.split('/').last) != item) {
        throw const FormatException('对端返回了其他目录的文件');
      }
      return item;
    }

    Json decode(Json raw) {
      final item = normalize(raw);
      directChild(item['path']);
      return item;
    }

    final cursor = response['cursor'];
    final full = response['entries'] is List;
    if ((cursor != null && (cursor is! String || cursor.length > 100)) ||
        !full && (!delta || cursor == null)) {
      throw const FormatException('对端未返回有效目录');
    }
    return {
      'cursor': ?cursor,
      'shareId': ?returned,
      if (full)
        'entries': <Json>[for (final item in response['entries']) decode(item)]
      else ...{
        'upserts': <Json>[for (final item in response['upserts']) decode(item)],
        'removed': <String>[
          for (final item in response['removed']) directChild(item),
        ],
      },
    };
  }
}

// A directory has one OS subscription and journal, even when both panes and
// several peers are looking at it. No timer enumerates inactive directories.
class _DirectoryPool {
  static const _limit = 24;
  final _active = <String, _DirectoryWatch>{};
  final _stamps = _FileStamps();

  void clear() {
    for (final watch in _active.values) {
      watch.close();
    }
    _active.clear();
  }

  Future<Json> read(
    Share share,
    String path,
    Object? cursor, {
    required bool force,
  }) async {
    final watch = _active.remove(path) ?? _DirectoryWatch(share, path, _stamps);
    if (_active.length >= _limit) {
      _active.remove(_active.keys.first)!.close();
    }
    _active[path] = watch;
    void retire() {
      if (_active[path] == watch) _active.remove(path);
      watch.close();
    }

    watch.idle?.cancel();
    try {
      return await watch.read(cursor, force: force);
    } on FileSystemException {
      retire();
      throw const FormatException(_directoryGone);
    } catch (_) {
      retire();
      rethrow;
    } finally {
      if (!watch.closed) {
        watch.idle?.cancel();
        watch.idle = Timer(const Duration(seconds: 24), retire);
      }
    }
  }
}

// Preserve exceptional versions across idle eviction and reconnects. Never
// reuse versions between shares, even when they have identical relative paths.
class _FileStamps {
  final _values = <(Share, String, int, int), String>{};

  String? version(Share share, Json item, {bool replaced = false}) {
    final key = (
      share,
      item['path'] as String,
      item['size'] as int,
      item['time'] as int,
    );
    if (replaced) {
      _values.remove(key);
      _values[key] = randomKey();
      if (_values.length > 2048) _values.remove(_values.keys.first);
    }
    return _values[key];
  }
}

class _DirectoryWatch {
  _DirectoryWatch(this.share, this.path, this.stamps);
  final Share share;
  final String path;
  final _FileStamps stamps;
  final _prefix = '${randomKey()}:';
  final _entries = <String, Json>{};
  // Only retain changed paths. Slow readers receive the latest value of each
  // path, and a full snapshot if their cursor predates the retained history.
  final _journal = <int, Set<String>>{};
  int _retained = 0, _version = 0;
  StreamSubscription<FileSystemEvent>? _events;
  String? _absolute;
  DateTime? _directoryTime;
  bool closed = false, _rescan = true, _sawEvent = false;
  final _sinceScan = Stopwatch();
  final _watchBackoff = Stopwatch();
  Map<String, bool> _dirty = {};
  Timer? idle;
  Future<void>? _refreshing;

  void close() {
    closed = true;
    idle?.cancel();
    unawaited(_events?.cancel().catchError((Object _) {}));
    _events = null;
  }

  void _listen(Directory directory) {
    if (_events != null || !FileSystemEntity.isWatchSupported) return;
    if (_watchBackoff.isRunning && _watchBackoff.elapsedMilliseconds < 5000) {
      return;
    }
    void lost() {
      _events = null;
      _rescan = true;
      _watchBackoff
        ..reset()
        ..start();
    }

    try {
      _events = directory.watch().listen(
        (event) {
          if (closed) return;
          _sawEvent = true;
          _mark(
            event.path,
            write: event is! FileSystemModifyEvent || event.contentChanged,
          );
          if (event is FileSystemMoveEvent) {
            final next = event.destination;
            if (next == null ||
                Platform.isWindows && p.equals(event.path, next)) {
              // The old spelling still resolves after a case-only rename.
              _rescan = true;
            }
            if (next != null) _mark(next);
          }
        },
        onDone: lost,
        onError: (Object _) => lost(),
        cancelOnError: true,
      );
    } on UnsupportedError {
      // Some storage providers only support periodic reconciliation.
    } on FileSystemException {
      // Watch handles may be temporarily exhausted.
    }
  }

  void _mark(String absolute, {bool write = true}) {
    if (!p.equals(p.dirname(absolute), _absolute!) || _dirty.length >= 512) {
      _rescan = true;
      return;
    }
    final name = p.basename(absolute);
    try {
      checkedName(name);
      _dirty[name] = write || _dirty[name] == true;
    } on FormatException {
      // Never expose staging files, trash or reserved names.
    }
  }

  Future<void> _refresh(bool force) async {
    final absolute = await share.resolve(path, allowRoot: true);
    final directory = Directory(absolute);
    final info = await directory.stat();
    if (info.type != FileSystemEntityType.directory) {
      throw const FormatException(_directoryGone);
    }
    if (_absolute != null && !p.equals(_absolute!, absolute)) {
      throw const FormatException(_directoryGone);
    }
    if (closed) throw const FormatException('目录订阅已失效，请刷新');
    _absolute = absolute;
    // Begin listening before enumerating, and detach this batch before any
    // disk I/O. Changes arriving during the read go into the next batch.
    // An Android FUSE mount can accept an inotify subscription yet suppress
    // external events. Catch directory-level changes with the stat we already
    // use for existence, and periodically reconcile in-place edits.
    final reconcileMs = _events == null
        ? 2500
        : (Platform.isAndroid ? 12000 : 30000);
    final scan =
        force ||
        _rescan ||
        (!_sawEvent && _directoryTime != info.modified) ||
        _sinceScan.elapsedMilliseconds >= reconcileMs;
    if (scan) _listen(directory);
    _rescan = false;
    _sawEvent = false;
    _directoryTime = info.modified;
    final dirty = _dirty;
    _dirty = {};
    final changed = <String>{};
    void apply(String key, Json? item) {
      final previous = _entries[key];
      if (item == null) {
        if (previous != null) {
          _entries.remove(key);
          changed.add(key);
          if (previous['dir'] == false) {
            // The same file name and mtime can reappear in a later batch.
            stamps.version(share, previous, replaced: true);
          }
        }
        return;
      }
      final same =
          previous != null &&
          previous['dir'] == item['dir'] &&
          previous['size'] == item['size'] &&
          previous['time'] == item['time'];
      if (same && (item['dir'] == true || dirty[item['name']] != true)) return;
      if (item['dir'] == false) {
        // Replacing a file can preserve its length and timestamp. Give the
        // thumbnail cache a new key if the OS still reported a write.
        final stamp = stamps.version(share, item, replaced: same);
        if (stamp != null) item['stamp'] = stamp;
      }
      _entries[key] = item;
      changed.add(key);
    }

    if (scan) {
      final missing = _entries.keys.toSet();
      for (final item in await share.list(path)) {
        missing.remove(item['path']);
        apply(item['path'], item);
      }
      for (final key in missing) {
        apply(key, null);
      }
      _sinceScan
        ..reset()
        ..start();
    } else {
      for (final name in dirty.keys) {
        apply(joinPath(path, name), await share.child(path, name));
      }
    }
    if (changed.isNotEmpty) {
      _journal[++_version] = changed;
      _retained += changed.length;
      while (_journal.length > 64 || _retained > 4096) {
        _retained -= _journal.remove(_journal.keys.first)!.length;
      }
    }
  }

  Future<Json> read(Object? cursor, {required bool force}) async {
    final update = _refreshing ??= _refresh(force || cursor == null);
    try {
      await update;
    } finally {
      if (_refreshing == update) _refreshing = null;
    }
    if (closed) throw const FormatException('目录订阅已失效，请刷新');
    final since =
        cursor is String && cursor.length <= 100 && cursor.startsWith(_prefix)
        ? int.tryParse(cursor.substring(_prefix.length))
        : null;
    final next = '$_prefix$_version';
    if (since == null ||
        since > _version ||
        since < _version - _journal.length) {
      return {
        'cursor': next,
        'entries': _entries.values.map(Json.from).toList(),
      };
    }
    final changes = <String>{
      for (final batch in _journal.entries)
        if (batch.key > since) ...batch.value,
    };
    return {
      'cursor': next,
      'upserts': <Json>[
        for (final key in changes)
          if (_entries[key] case final item?) Json.from(item),
      ],
      'removed': <String>[
        for (final key in changes)
          if (!_entries.containsKey(key)) key,
      ],
    };
  }
}
