import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;

import '../platforms.dart';
import '../thumbnail_format.dart';
import '../viewers/documents/preview.dart' show officeCover;
import 'chat_store.dart';
import 'legacy_cover.dart';
import 'mesh.dart';
import 'storage.dart';
import 'sync_index.dart';
import 'sync_plan.dart';
import 'sync_store.dart';
import 'thumbnail_store.dart';

part 'chat.dart';
part 'chat_draft.dart';
part 'chat_media.dart';
part 'clear_local.dart';
part 'contact_name.dart';
part 'message_removal.dart';
part 'mcp.dart';
part 'clipboard.dart';
part 'transfer.dart';
part 'share_inbox.dart';
part 'resumable.dart';
part 'drop.dart';
part 'export.dart';
part 'thumbnails.dart';
part 'directory_delta.dart';
part 'folder_sync.dart';
part 'sync_transport.dart';
part 'terminal_session.dart';
part 'viewer_session.dart';
part 'content_location.dart';

String message(Object e) => switch (e) {
  FormatException() => e.message,
  SocketException() => '连接失败，请检查网络和对端是否在前台',
  FileSystemException() => '文件不可用或没有访问权限',
  TimeoutException() => '连接超时，请重试',
  HandshakeException() => '设备证书不匹配，请核对设备',
  _ => '操作失败，请检查连接和访问权限',
};

class Desk extends Mesh {
  Desk(super.native, {super.port, super.testing});
  late Share share;
  final _covers = ThumbnailStore();
  final _generating = <String, Future<Json>>{};
  int _decoding = 0;
  final _decodeWaiters = <Completer<void>>[];
  final _directories = _DirectoryPool();
  final _folderStore = SyncStore();
  final _contentPaths = <String, String>{};
  final _syncIndex = SyncIndex();
  final _syncJobs = <String, _SyncJob>{};
  Timer? _syncTimer;
  // Only visible mutations of this share, never staging or private chat files.
  int _shareRevision = 0;
  void _shareChanged() => _shareRevision++;
  // The opaque ID survives restarts and route changes. Never send the
  // absolute path in peer status. Older peers do not supply an ID.
  String? _scope(String device) {
    final value = device == id
        ? settings['shareId']
        : peers[device]?['stats']?['shareId'];
    return validId(value) ? value as String : null;
  }

  void _checkScope(dynamic expected, [String? device]) {
    if (expected != null && expected != _scope(device ?? id)) {
      throw const FormatException('共享目录已更换，请重新选择文件和目标目录');
    }
  }

  late String defaultRoot;
  final _tasks = <Json>[];
  final _offers = <Json>[];
  final _pendingDrops = <String, _DropPlan>{};
  final _releasedUploads = <(String, String)>{};
  final _outbox = <String, Json>{};
  final _committing = <Json>{};
  ChatStore? _chats;
  late Share _chatFiles;
  String? _chatRoot;
  final _sendingText = <String>{};
  final _chatRetries = <String, Timer>{};
  final _chatDelays = <String, int>{};
  late final Set<ChatFileAction> _chatActions;
  final _notifying = <String>{};
  final _workers = <String, Future<void>>{};
  final _exports = <String, Json>{};
  final _retry = <String, int>{};
  final _samples = <String, (int, int)>{};
  final _hashes = <String, Future<String>>{};
  Share? _sharedInbox;
  bool _processingShares = false;
  Future<void> _reclaimShares = Future.value();
  String? _shareError;
  Timer? _watch;
  Timer? _saveTimer;
  bool _stopping = false;
  Completer<void>? _maintenance;
  int _contentUsers = 0;
  int _generation = 0;
  int _savedCursor = 0;
  int _lastCacheCheck = 0;
  int _liveTransfers = 0;
  int _runningCopies = 0;
  final _resending = <String>{};
  final _offerSlots = <String, Completer<void>>{};
  final _inboxRetry = <String, int>{};
  Future<void>? _receiptSave;
  Future<void>? _inboxSave, _queuedInboxSave;
  static const _powerSampleMs = 12000;
  @override
  bool get busyTransferring => _liveTransfers > 0;
  Json get _displaySettings => {
    'theme': settings['theme'] ?? 'system',
    'powerSave': settings['powerSave'] == true,
    'eink': settings['eink'] == true,
  };
  final _links = <String, (String, String, String?)>{};
  final _chatLinks = <String, (String, String)>{};
  final _drafts = <String, _DraftFile>{};
  final _draftBusy = <String>{};
  Completer<void>? _draftPublishing;
  _ViewerSession? _viewerSession;
  late String _viewerCache;
  _TerminalSession? _terminal;
  final _terminalStarts = <String, int>{};
  @override
  void onEndpointClosed([String? key]) {
    final session = _terminal;
    if (session != null && (key == null || session.device == key)) {
      unawaited(_closeTerminal(session));
    }
  }

  Json? _clip;
  bool _readingClipboard = false;
  bool _pullingClipboard = false;
  Json _stats = {};
  int _updated = 0;
  HttpServer? _loop;
  final secret = randomKey();
  String get origin => 'http://127.0.0.1:${_loop!.port}';
  List get recent => settings['recent'] ??= [];
  Json get saved => settings['saved'] ??= <String, dynamic>{};
  Future<void> _syncWindow() async {
    if (platform != 'Windows' || testing) return;
    try {
      await native('appearance', _displaySettings);
    } catch (_) {
      // A host that cannot recolor its window controls still uses the theme.
    }
  }

  Future<void> start({Directory? web, bool activate = true}) async {
    final info = Json.from(await native('info', {}));
    settings['powerSave'] ??= false;
    settings['eink'] ??= false;
    await initNetwork(info);
    _chatActions = chatFileActions(platform, info['chatFileActions']);
    await _syncWindow();
    defaultRoot = info['root'];
    share = Share(
      Directory(settings['root'] ?? defaultRoot),
      onChange: _shareChanged,
    );
    // Only the engine creates a missing default folder. Persist a new scope
    // first so old jobs never interpret a rebuilt share as mass deletion.
    final isDefault = p.equals(share.root.path, defaultRoot);
    final previous = settings['lastSharedPath'] as String?;
    final needsRoot = isDefault && !await share.root.exists();
    final reset =
        needsRoot || previous != null && !p.equals(previous, share.root.path);
    if (reset || !validId(settings['shareId']) || previous == null) {
      if (reset || !validId(settings['shareId'])) {
        settings['shareId'] = randomKey();
      }
      if (reset) settings['saved'] = <String, dynamic>{};
      settings['lastSharedPath'] = share.root.path;
      await persist();
    }
    if (needsRoot) {
      await share.root.create(recursive: true);
    }
    await _openContentLocations(info);
    if (platform == 'Android' && info['sharedInboxRoot'] is String) {
      _sharedInbox = Share(Directory(info['sharedInboxRoot']));
    }
    _restoreSync();
    _loop = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _loop!.listen((r) => _local(r, web), onError: (_) {});
    _restoreTransfers();
    _restoreChat();
    if (_chats != null) await _recoverDrafts();
    await _recoverStagedShares();
    if (activate) await setActive(true);
  }

  // Changing the binding temporarily pauses the endpoint. It must never
  // overwrite a foreground/background transition received during a save.
  bool _visible = false;
  bool _targetActive = false;
  int _activityVersion = 0;
  int _networkChanges = 0;
  Future<void> _activity = Future.value();
  Future<void> _closing = Future.value();
  Future<void> _networkWrites = Future.value();

  @override
  Future<void> setActive(bool value) {
    _visible = value;
    return _applyActivity();
  }

  Future<void> _applyActivity() {
    final enable = _visible && !_stopping && _networkChanges == 0;
    if (enable == _targetActive) return _activity;
    _targetActive = enable;
    return _activity = _transition(enable, ++_activityVersion);
  }

  Future<void> _transition(bool value, int version) async {
    if (!value) {
      if (!active) {
        await _closing;
        return;
      }
      _directories.clear();
      _suspendSync();
      _generation++;
      _pauseTextQueue();
      _watch?.cancel();
      _watch = null;
      for (final t in _tasks.where(_activeTask)) {
        if (t['from'] != id || t['to'] != id) {
          _disconnected(t);
        }
      }
      // Invalidate pending scans synchronously. A later resume waits only
      // for socket shutdown, never for a stalled scan of the old network.
      await (_closing = super.setActive(false));
      return;
    }
    await _closing;
    if (version != _activityVersion) return;
    await super.setActive(true);
    if (version == _activityVersion && active) {
      _watchTransfers();
      _flushTexts();
      _scheduleSync();
    }
  }

  Future<void> _switchNetwork(Json args) async {
    final changes = {
      'bluetooth': args['bluetooth'] == true,
      'wired': args['wired'] == true,
      'adapter': args['adapter'],
    };
    if (changes['adapter'] != null && changes['adapter'] is! String) {
      throw const FormatException('无效的网卡');
    }
    final previous = _networkWrites;
    final done = Completer<void>();
    _networkWrites = done.future;
    _networkChanges++;
    try {
      await _applyActivity();
      await previous;
      if (_stopping) return;
      final old = {
        for (final key in changes.keys)
          if (settings.containsKey(key)) key: settings[key],
      };
      settings.addAll(changes);
      try {
        await persist();
      } catch (_) {
        for (final key in changes.keys) {
          settings.remove(key);
        }
        settings.addAll(old);
        rethrow;
      }
      peers.removeWhere((key, _) => !trusted.containsKey(key));
    } finally {
      _networkChanges--;
      done.complete();
      await _applyActivity();
    }
  }

  @override
  void onPeerOnline(String key) {
    _resetTextRetry(key);
    _flushTexts(key);
  }

  @override
  Future<void> refresh() async {
    await super.refresh();
    if (active && !_stopping) _flushContactNames();
  }

  @override
  Future<void> onContactRemoved(String key, {required bool eraseChat}) async {
    if (key == id || !validId(key)) throw const FormatException('设备无效');
    await _forgetDrafts(key);
    _pendingDrops.removeWhere(
      (_, plan) => plan.target == key || plan.jobs.any((j) => j['from'] == key),
    );
    _forgetChat(key);
    _forgetSync(key);
    await _forgetTransfers(key);
    _covers.clear(key);
    if (eraseChat) {
      if (_chats != null) _finishChatImport();
      _chatLinks.removeWhere((_, entry) => entry.$1 == key);
      await _retireChatTasks(key);
      await _chats?.eraseConversation(key, id);
      await persist();
    }
  }

  Future<void> stop() async {
    _stopping = true;
    await _maintenance?.future;
    await _forgetDrafts();
    if (_viewerSession != null) await _closeViewer(_viewerSession!);
    _pendingDrops.clear();
    _saveTimer?.cancel();
    await setActive(false);
    await _networkWrites;
    await Future.wait([for (final job in _syncJobs.values) ?job.running]);
    _folderStore.close();
    await Future.wait(
      _workers.values.map((job) => job.catchError((Object _) {})).toList(),
    );
    await _receiptSave?.catchError((Object _) {});
    await (_queuedInboxSave ?? _inboxSave)?.catchError((Object _) {});
    await persist();
    await _loop?.close(force: true);
    _chats?.close();
    _chats = null;
    _covers.close();
  }

  Future<Json> stats() async {
    if (now - _updated >= (savingPower ? _powerSampleMs : 2800)) {
      _updated = now;
      try {
        _stats = Json.from(await native('stats', {'root': share.root.path}));
      } catch (_) {}
    }
    if (_clip != null && now - _clip!['at'] > 600000) _clip = null;
    return {..._stats, 'name': name, 'clip': _clip};
  }

  Future<Json> snapshot({String? chatPeer, Set<String>? messageIds}) async {
    _expireOffers();
    final incoming = await _inboxSnapshot();
    await _checkSaved();
    final devices = [
      {
        'id': id,
        'name': name,
        'platform': platform,
        'self': true,
        'host': addresses.join(' · '),
        'stats': await stats(),
        'online': true,
        'paired': true,
      },
      for (final e in peers.entries)
        {
          ...e.value,
          if (usesUsb(e.value)) 'usbConnected': true,
          'paired': trusted.containsKey(e.key),
          'pendingName': ?trusted[e.key]?['pendingName'],
          'write': trusted[e.key]?['write'] == true,
          'terminalAllowed': trusted[e.key]?['terminal'] == true,
          'autoReceive': trusted[e.key]?['autoReceive'] != false,
          'clipboardAllowed': trusted[e.key]?['clipboardAllowed'] != false,
          'routes': routes[e.key]?.keys.toList() ?? [],
        },
    ];
    // A deterministic preference for initiating coordination, without a server role in the UI.
    final others = devices.sublist(1)
      ..sort((a, b) {
        int rank(Json e) =>
            (e['online'] == true
                ? 0
                : e['paired'] == true
                ? 4
                : 8) +
            (isDesktopPlatform(e['platform']) ? 0 : 1);
        return rank(a) != rank(b)
            ? rank(a).compareTo(rank(b))
            : a['id'].compareTo(b['id']);
      });
    devices.setRange(1, devices.length, others);
    // A chat window already has the summary of every conversation. Send live
    // progress only for the loaded file bubbles. Other callers (including
    // the transfer manager) still request the complete, independent snapshot.
    List<Json> progress(List<Json> rows) {
      if (chatPeer == null || messageIds == null) {
        return rows.map(Json.from).toList();
      }
      if (messageIds.isEmpty) return <Json>[];
      return [
        for (final row in rows)
          if (row['chat'] == true &&
              (row['outgoing'] == true
                  ? row['to'] == chatPeer && messageIds.contains(row['key'])
                  : row['from'] == chatPeer &&
                        messageIds.contains(row['receipt'])))
            Json.from(row),
      ];
    }

    return {
      ..._displaySettings,
      ...incoming,
      'relay': settings['relay'] == true,
      'devices': devices,
      'root': share.root.path,
      'thumbnails': true,
      'thumbnailBytes': _covers.bytes,
      'thumbnailCount': _covers.count,
      'shareId': settings['shareId'],
      'shareRevision': _shareRevision,
      'syncJobs': [for (final job in _syncJobs.values) job.snapshot()],
      if (platform == 'Windows' && _terminal?.open == true)
        'terminalSession': _terminal!.view,
      'networks': networks,
      'adapter': adapter,
      'wired': usb,
      'bluetooth': bluetooth,
      'binding': binding,
      'warning': warning,
      // Android calls the engine directly. Keep its previous snapshot stable
      // so the UI can detect newly arrived offers and completed transfers.
      'chats': _chats?.summaries() ?? [],
      'chatRoot': _chatRoot,
      'chatFileActions': [for (final action in _chatActions) action.name],
      'tasks': progress(_tasks),
      if (_exports.isNotEmpty) 'export': _exportProgress,
      'offers': progress(_offers),
      'recent': recent.toList(),
      'downloaded': Json.from(saved),
      'pin': now < pinUntil ? pin : null,
      'pinUntil': pinUntil,
      ...pairingState(),
    };
  }

  @override
  Future<void> servePeer(HttpRequest q, String key, bool writable) =>
      _usingContent(() => _servePeer(q, key, writable));

  Future<void> _servePeer(HttpRequest q, String key, bool writable) async {
    final grant = trusted[key];
    void checkGrant() {
      if (grant == null || !identical(grant, trusted[key])) {
        throw const FormatException('配对已经解除');
      }
    }

    final r = q.response;
    final path = q.uri.queryParameters['path'] ?? '';
    switch (q.uri.path) {
      case '/contact-name':
        await _receiveContactName(q, key);
        return;
      case '/status':
        reply(r, {
          ...await stats(),
          'writable': writable,
          'replace': true,
          'thumbnails': true,
          'folderSync': true,
          'contactName': 1,
          'clipboard': _clipboardProtocol,
          'terminalApproval': platform == 'Windows',
          'terminalAllowed':
              platform == 'Windows' && trusted[key]?['terminal'] == true,
          'shareId': settings['shareId'],
          'shareRevision': _shareRevision,
          'routes': shareRoutes(key),
          'needsReverse': needsReverse(key),
        });
        return;
      case '/clipboard':
        await _serveClipboard(q, key);
        return;
      case '/sync-index':
      case '/sync-apply':
        await _serveSync(q, key, writable);
        return;
      case '/thumbnail':
        if (q.method != 'POST') throw const FormatException('请求无效');
        final input = await body(q, limit: 8192);
        final cover = await _thumbnail(id, input);
        if (!trusted.containsKey(key)) throw const FormatException('请重新配对');
        reply(r, cover);
        return;
      case '/chat':
        if (q.method != 'POST') throw const FormatException('消息无效');
        final text = await body(q);
        checkGrant();
        _receiveText(key, text);
        reply(r, {});
        return;
      case '/file':
        _checkScope(q.headers.value('x-sync-share'));
        if (q.method == 'GET' || q.method == 'HEAD') {
          final chat = q.headers.value('x-sync-chat');
          final file = chat == null
              ? await _offeredFile(key, path)
              : await _attachment(key, chat, path);
          await _duringTransfer(() => _stream(q, id, path, attachment: file));
          return;
        }
        if (q.method == 'PUT' && writable) {
          await _duringTransfer(
            () => share.write(
              path,
              q.timeout(const Duration(seconds: 35)),
              q.contentLength,
            ),
          );
          reply(r, {});
          return;
        }
      case '/version':
      case '/resume':
      case '/upload':
        await _serveResume(q, key, writable);
        return;
      case '/terminal-connect':
        await _acceptTerminal(q, key);
        return;
      case '/offer':
        if (q.method != 'POST') throw const FormatException('邀请无效');
        final a = await body(q, limit: 8192);
        checkGrant();
        final item = normalize(a);
        final receipt = a['receipt'];
        if (receipt != null && !validId(receipt)) {
          throw const FormatException('邀请无效');
        }
        _expireOffers();
        final chat = a['chat'] == true;
        if (chat &&
            (!validId(receipt) ||
                item['dir'] == true ||
                item['path'] != item['name'] ||
                (a['name'] != null && a['name'] != item['name']))) {
          throw const FormatException('无效的文件消息');
        }
        if (receipt != null) {
          final known = _knownOffer(key, receipt, item, chat);
          if (known != null) {
            // Concurrent retries can see an in-memory offer before the first
            // request has committed it. Acknowledge only a durable queue.
            if (chat &&
                (known['state'] == 'waiting' ||
                    known['state'] == 'pending' ||
                    _outbox.containsKey('receipt/$key/$receipt'))) {
              await _persistInbox();
            }
            reply(r, known);
            return;
          }
        }
        if (chat && a['checkOnly'] == true) {
          reply(r, {'state': 'error'});
          return;
        }
        if (_offers.length >= _inboxLimit) {
          throw const FormatException(_inboxFull);
        }
        _offers.insert(0, {
          if (chat) 'chat': true,
          ...item,
          'from': key,
          'offer': randomKey(),
          'at': now,
          'receipt': ?receipt,
        });
        final incoming = _offers.first;
        if (chat) _inboxFile(incoming);
        if (trusted[key]?['autoReceive'] != false) {
          reply(r, await _acceptAutomatically(incoming));
        } else {
          await persist();
          reply(r, {if (chat) 'state': 'pending'});
        }
        return;
      case '/receipt':
        if (q.method != 'POST') throw const FormatException('回执无效');
        await _applyReceipt(key, await body(q, limit: 2048));
        reply(r, {});
        return;
      case '/withdraw':
        final a = await body(q, limit: 1024);
        await _withdraw(key, a['key']);
        reply(r, {});
        return;
      case '/list':
        final a = await body(q);
        _checkScope(a['shareId']);
        if (a['watch'] == true && a['strict'] != true) {
          final result = await _readDirectory(a);
          if (!trusted.containsKey(key)) throw const FormatException('请重新配对');
          reply(r, result);
          return;
        }
        final current = share;
        final items = a['strict'] == true
            ? await current.listForCopy(a['path'])
            : await current.list(a['path']);
        if (current != share) throw const FormatException('共享目录已更换，请刷新');
        reply(r, {'entries': items, 'shareId': settings['shareId']});
        return;
      case '/change':
        if (writable) {
          final a = await body(q);
          _checkScope(a['shareId']);
          if (a['action'] == 'moveChecked') {
            await _moveChecked(a);
          } else {
            await change(id, a['action'], a['path'], a['newName']);
          }
          reply(r, {});
          return;
        }
    }
    throw const FormatException('对方未开启远程写入');
  }

  Json normalize(Json item) {
    final path = item['path'] as String;
    if (item['size'] is! int || item['size'] < 0) {
      throw const FormatException('文件大小无效');
    }
    for (final part in path.split('/')) {
      checkedName(part);
    }
    return {
      'name': path.split('/').last,
      'path': path,
      'dir': item['dir'] == true,
      'size': item['size'] as int,
      'time': item['time'] as int,
      if (validId(item['stamp'])) 'stamp': item['stamp'],
    };
  }

  Future<List<Json>> entries(
    String device,
    String path, {
    bool strict = false,
    String? scope,
  }) async {
    if (device == id) {
      _checkScope(scope);
      return strict ? share.listForCopy(path) : share.list(path);
    }
    final response = await remote(device, 'list', {
      'path': path,
      if (strict) 'strict': true,
      'shareId': ?(scope ?? _scope(device)),
    });
    return [for (final raw in response['entries']) normalize(raw)];
  }

  Future<void> change(
    String device,
    String action,
    String path, [
    String? next,
  ]) async {
    if (device == id) {
      await share.change(action, path, next);
      if (action == 'trash' || action == 'rename' || action == 'move') {
        _clearLocation(path);
        await persist();
      }
    } else {
      await remote(device, 'change', {
        'shareId': ?_scope(device),
        'action': action,
        'path': path,
        'newName': next,
      });
    }
  }

  // If one downloaded child is gone, its parent is no longer fully available.
  bool _invalidateSaved(String local) {
    final before = saved.length;
    String canonical(String value) =>
        platform == 'Windows' ? value.toLowerCase() : value;
    final removed = canonical(local);
    saved.removeWhere((_, entry) {
      final path = canonical(entry['path']);
      return path == removed ||
          path.startsWith('$removed/') ||
          removed.startsWith('$path/');
    });
    return before != saved.length;
  }

  // Also catch removals made outside SyncDesk. Bound disk I/O per UI poll.
  Future<void> _checkSaved() async {
    if (saved.isEmpty) return;
    if (savingPower && now - _lastCacheCheck < _powerSampleMs) return;
    _lastCacheCheck = now;
    final batch = saved.entries
        .skip(_savedCursor % saved.length)
        .take(32)
        .toList();
    _savedCursor = (_savedCursor % saved.length + batch.length) % saved.length;
    final missing = <String>[];
    await Future.wait(
      batch.map((entry) async {
        final record = entry.value;
        final String relative = record['path'];
        final path = p.joinAll([
          share.root.path,
          ...relative.split('/').map(checkedName),
        ]);
        final type = await FileSystemEntity.type(path, followLinks: false);
        final expected = record['dir'] == true
            ? FileSystemEntityType.directory
            : FileSystemEntityType.file;
        if (identical(saved[entry.key], record) &&
            (type == FileSystemEntityType.notFound ||
                type == FileSystemEntityType.link ||
                (record.containsKey('dir') && type != expected))) {
          missing.add(relative);
        }
      }),
    );
    bool changed = false;
    for (final path in missing) {
      if (_invalidateSaved(path)) changed = true;
    }
    if (changed) await persist();
  }

  Future<void> _stream(
    HttpRequest q,
    String device,
    String path, {
    File? attachment,
    String? scope,
  }) async {
    final r = q.response;
    final range = q.headers.value('range');
    final isHead = q.method == 'HEAD';
    final mime = lookupMimeType(path) ?? 'application/octet-stream';
    r.headers
      ..set('accept-ranges', 'bytes')
      ..set('cache-control', 'no-store')
      ..set('content-security-policy', "default-src 'none'; sandbox")
      ..set('x-content-type-options', 'nosniff')
      ..set(
        'content-type',
        mime.startsWith('image/') ||
                mime.startsWith('audio/') ||
                mime.startsWith('video/')
            ? mime
            : 'application/octet-stream',
      );
    if (device != id) {
      final remote = await request(
        device,
        'file',
        path: path,
        range: range,
        head: isHead,
        headers: {'x-sync-share': ?scope},
      );
      r.statusCode = remote.statusCode;
      r.contentLength = remote.contentLength;
      final cr = remote.headers.value('content-range');
      if (cr != null) r.headers.set('content-range', cr);
      if (isHead) {
        await remote.drain<void>();
      } else {
        await r.addStream(remote);
      }
      return;
    }
    final f = attachment ?? File(await share.resolve(path));
    final stat = await f.stat();
    final length = stat.size;
    final expected = q.headers.value('x-sync-time');
    if (expected != null) {
      if (stat.type != FileSystemEntityType.file ||
          expected != stat.modified.millisecondsSinceEpoch.toString()) {
        throw const FormatException('源文件已更改，请重新选择');
      }
      r.headers.set('x-sync-time', expected);
    }
    final bytes = byteRange(range, length);
    if (bytes == null) {
      r.statusCode = 416;
      r.headers.set('content-range', 'bytes */$length');
      return;
    }
    final (from, end) = bytes;
    if (range != null) {
      r.statusCode = 206;
      r.headers.set('content-range', 'bytes $from-${end - 1}/$length');
    }
    r.contentLength = end - from;
    if (!isHead) await r.addStream(f.openRead(from, end));
  }

  // Include remote reads and writes. They do not necessarily have a local task.
  Future<void> _duringTransfer(Future<void> Function() action) async {
    _liveTransfers++;
    if (_liveTransfers == 1 && savingPower) updateCadence();
    try {
      await action();
    } finally {
      _liveTransfers--;
      // The next clock tick returns to idle. Re-arming after every short
      // request could indefinitely postpone discovery during video playback.
    }
  }

  String link(String device, String path, {String? scope}) {
    final token = randomKey();
    _links[token] = (device, path, scope ?? _scope(device));
    if (_links.length > 100) _links.remove(_links.keys.first);
    return '$origin/file/$token/${Uri.encodeComponent(path.split('/').last)}';
  }

  Future<Json> call(String op, [Json a = const {}]) async {
    if (op == 'clearLocalContent') {
      if (a.isNotEmpty) throw const FormatException('清空操作不接受路径或设备参数');
      return _contentMaintenance(_clearLocalContent);
    }
    if (op == 'moveLocalContent') return _moveLocalContent(a);
    return _usingContent(() => _call(op, a));
  }

  Future<Json> _call(String op, Json a) async {
    final String device = a['device'] ?? id, path = a['path'] ?? '';
    switch (op) {
      case 'state':
        if (a['chatPeer'] is String && a['messageIds'] is List) {
          return snapshot(
            chatPeer: a['chatPeer'],
            messageIds: Set<String>.from(a['messageIds']),
          );
        }
        return snapshot();
      case 'sendShared':
      case 'dismissShared':
        return _processShares(a, dismiss: op == 'dismissShared');
      case 'viewerProgress':
      case 'pdfOpen':
      case 'pdfPage':
      case 'pdfClose':
      case 'cadOpen':
      case 'cadTile':
      case 'cadClose':
        return _viewerRpc(op, a);
      case 'syncCreate':
      case 'syncPause':
      case 'syncNow':
      case 'syncRemove':
      case 'syncResolve':
        return _syncRpc(op, a);
      case 'chatPasteRead':
        return _chatPasteRead(a);
      case 'chatDraftAdd':
      case 'chatDraftRemove':
      case 'chatDraftPreview':
      case 'chatDraftList':
      case 'chatDraftSend':
        return _chatDraft(op, a);
      case 'chatPasteSend':
        return _chatPasteSend(a);
      case 'thumbnail':
        return _thumbnail(device, a);
      case 'clearThumbnails':
        _covers.clear();
        return {};
      case 'exportFiles':
        return _exportFiles(a);
      case 'cancelExport':
        _exports[a['token']]?['cancelled'] = true;
        return {};
      case 'chatThumbnail':
      case 'chatExport':
        return _chatMedia(op, a);
      case 'chatSearch':
      case 'chatLocate':
      case 'chatFavorite':
      case 'chatUsed':
      case 'chatList':
      case 'chatImport':
      case 'chatDrop':
      case 'chatPreview':
      case 'chatSend':
      case 'chatForward':
      case 'chatReveal':
      case 'chatRetry':
      case 'chatOpen':
        return _chatRpc(op, device, a);
      case 'chatDelete':
        // Deletion replays the import journal. Wait for the current draft's
        // save so a failed queue commit cannot publish it prematurely.
        if (_draftPublishing != null) await _draftPublishing!.future;
        return _deleteMessages(device, a);
      case 'chatDragOut':
        return _dragChatOut(device, a);
      case 'renameContact':
        return _renameContact(device, a['name']);
      case 'removeContact':
        if (!validId(device) || device == id || !trusted.containsKey(device)) {
          throw const FormatException('好友不存在或已经删除');
        }
        await removeContact(device, eraseChat: true);
        return {};
      case 'display':
        final previous = _displaySettings;
        final changes = <String, dynamic>{};
        for (final key in previous.keys) {
          if (!a.containsKey(key)) continue;
          if (key == 'theme') {
            if (!const {'system', 'light', 'dark'}.contains(a[key])) {
              throw const FormatException('外观选项无效');
            }
          } else if (a[key] is! bool) {
            throw const FormatException('显示选项需要布尔值');
          }
          if (a[key] != previous[key]) changes[key] = a[key];
        }
        if (changes.isNotEmpty) {
          settings.addAll(changes);
          updateCadence();
          try {
            await persist();
          } catch (_) {
            for (final key in changes.keys) {
              if (settings[key] == changes[key]) settings[key] = previous[key];
            }
            updateCadence();
            rethrow;
          }
          if (changes.containsKey('theme') || changes.containsKey('eink')) {
            await _syncWindow();
          }
        }
        return _displaySettings;
      case 'refresh':
        _lastCacheCheck = _updated = 0;
        await refreshNow();
        if (device != id && trusted.containsKey(device)) {
          unawaited(check(device));
        }
        break;
      case 'list':
        if (a['watch'] == true) return _browse(device, path, a);
        return {'entries': await entries(device, path, scope: a['shareId'])};
      case 'delta':
        return _browse(device, path, a, delta: true);
      case 'change':
        _checkScope(a['shareId'], device);
        if (a['action'] == 'move' && a['ask'] == true) {
          return _dropTransfer({
            'ask': true,
            'to': device,
            'toShare': ?a['shareId'],
            'folder': a['newName'],
            'items': [
              {...a, 'device': device},
            ],
          }, move: true);
        }
        await change(device, a['action'], path, a['newName']);
        break;
      case 'pin':
        return {'pin': issuePin(a['expected'])};
      case 'terminalConnect':
      case 'terminalStop':
      case 'terminalGrant':
        return _terminalRpc(op, device, a);
      case 'autoReceive':
        if (!trusted.containsKey(device) || a['enabled'] is! bool) {
          throw const FormatException('请先配对设备');
        }
        trusted[device]['autoReceive'] = a['enabled'];
        await persist();
        return {};
      case 'pairRequest':
      case 'pairCancel':
      case 'pairAnswer':
        return pairingAction(op, device, a);
      case 'endPin':
        pin = null;
        updateCadence();
        break;
      case 'probe':
        return {'device': await probe(a['ip'])};
      case 'pair':
        await pair(device, a['pin']);
        break;
      case 'forget':
        await onContactRemoved(device, eraseChat: false);
        await forget(device);
        break;
      case 'grant':
        trusted[device]['write'] = a['write'] == true;
        await persist();
        break;
      case 'name':
        final label = checkedName(a['name']);
        if (label.length > 80) throw const FormatException('设备名称不能超过 80 个字符');
        settings['name'] = label;
        await persist();
        broadcast();
        break;
      case 'bluetoothSettings':
      case 'tetherSettings':
        await native(op, {});
        break;
      case 'relay':
        await setRelay(a['enabled'] == true);
        break;
      case 'network':
        await _switchNetwork(a);
        break;
      case 'root':
        _expireOffers();
        if (busyTransferring || _tasks.any(_activeTask)) {
          throw const FormatException('请先完成传输');
        }
        final root = a['reset'] == true
            ? defaultRoot
            : await native('pickRoot', {});
        if (root == null) break;
        final dir = Directory(root);
        final rebuild = root == defaultRoot && !await dir.exists();
        final recreateCurrent = rebuild && p.equals(share.root.path, dir.path);
        if (rebuild) {
          if (recreateCurrent) {
            _suspendSync();
            settings['shareId'] = randomKey();
            await persist();
          }
          await dir.create(recursive: true);
        }
        if (!await dir.exists()) throw const FormatException('目录不存在');
        if (busyTransferring || _tasks.any(_activeTask)) {
          throw const FormatException('请先完成传输');
        }
        await _checkChatBoundary(dir);
        await _covers.checkRoot(dir);
        await _folderStore.checkRoot(dir);
        if (busyTransferring || _tasks.any(_activeTask)) {
          throw const FormatException('请先完成传输');
        }
        if (!rebuild && p.equals(share.root.path, dir.path)) break;
        _pendingDrops.clear();
        _directories.clear();
        _suspendSync();
        if (!recreateCurrent) settings['shareId'] = randomKey();
        _covers.clear(id);
        _shareChanged();
        share = Share(dir, onChange: _shareChanged);
        _scheduleSync();
        _lastCacheCheck = _updated = 0;
        settings['root'] = root;
        settings['lastSharedPath'] = root;
        _clip = null;
        _links.clear();
        saved.clear();
        recent.removeWhere((e) => e['device'] == id);
        await persist();
        break;
      case 'import':
      case 'paste':
        final dir = await share.resolve(path, allowRoot: true);
        final count = await native(op, {'dir': dir});
        if (count is int && count > 0) _shareChanged();
        return {'count': count};
      case 'open':
      case 'reveal':
        await native(op, {
          'path': await share.resolve(path, allowRoot: op == 'reveal'),
        });
        break;
      case 'clipboardGrant':
        if (!trusted.containsKey(device) || a['enabled'] is! bool) {
          throw const FormatException('请选择已配对的设备');
        }
        trusted[device]['clipboardAllowed'] = a['enabled'];
        await persist();
        break;
      case 'clipboardPull':
        return _pullClipboard(device);
      case 'clip':
        _checkScope(a['shareId']);
        _clip = {...normalize(a), 'at': now};
        if (a['dir'] != true && a['system'] == true) {
          await native('copy', {'path': await share.resolve(path)});
        }
        break;
      case 'send':
        _checkScope(a['shareId']);
        final t = _outgoing(device, a, randomKey());
        await _commitJobs([t]);
        await _dispatch(t, propagate: true);
        break;
      case 'sendMany':
        for (final item in a['items']) {
          _checkScope(item['shareId']);
        }
        final targets = List<String>.from(a['devices']).toSet();
        final items = [
          for (final item in a['items']) normalize(Json.from(item)),
        ];
        final count = targets.length * items.length;
        if (count == 0) throw const FormatException('请选择文件和目标设备');
        if (count > 512) throw const FormatException('单次最多创建 512 个发送任务，请分批发送');
        final batch = randomKey();
        final queues = [
          for (final target in targets)
            [for (final item in items) _outgoing(target, item, batch)],
        ];
        await _commitJobs(queues.expand((e) => e));
        for (final queue in queues) {
          unawaited(_sendBatch(queue));
        }
        return {'count': count, 'batch': batch};
      case 'answer':
        _expireOffers();
        final first = _offers
            .where((e) => e['offer'] == a['offer'])
            .firstOrNull;
        if (first == null) throw const FormatException('邀请已失效');
        if (a['accept'] == true && a['ask'] == true && first['chat'] != true) {
          // The remote offer owns the source and receipt. Ignore any source
          // metadata or destination path supplied by the answer dialog.
          return _dropTransfer({
            'ask': true,
            'to': id,
            'items': [
              {...first, 'device': first['from']},
            ],
          }, offer: first);
        }
        _offers.remove(first);
        if (a['accept'] == true) {
          await _startTransfer(first['from'], first, id, '', offer: first);
        } else {
          _markOffer(first, 'declined');
          await _receipt(first, 'declined');
        }
        break;
      case 'transfer':
        _checkScope(a['shareId'], device);
        _checkScope(a['toShare'], a['to'] ?? id);
        if (a['ask'] == true) {
          return _dropTransfer({
            'ask': true,
            'to': a['to'] ?? id,
            'toShare': ?a['toShare'],
            'folder': a['folder'] ?? '',
            'items': [
              {...a, 'device': device},
            ],
          });
        }
        await _startTransfer(device, a, a['to'] ?? id, a['folder'] ?? '');
        break;
      case 'dropTransfer':
        return _dropTransfer(a);
      case 'resolveDrop':
        return _resolveDrop(a);
      case 'cancel':
        final t = _tasks.singleWhere((e) => e['key'] == a['key']);
        await _cancel(t);
        break;
      case 'clearTasks':
        _clearFinished();
        await persist();
        break;
      case 'clearRecent':
        recent.clear();
        await persist();
        break;
      case 'preview':
        _checkScope(a['shareId'], device);
        final scope = _scope(device);
        recent.removeWhere((e) => e['device'] == device && e['path'] == path);
        recent.insert(0, {
          'device': device,
          'shareId': ?scope,
          ...normalize(a),
          'at': now,
          'source': device == id ? name : peers[device]?['name'],
          if (a['subtitle'] != null) 'subtitle': a['subtitle'],
        });
        if (recent.length > 60) recent.removeLast();
        await persist();
        return {
          'url': link(device, path, scope: scope),
          if (a['subtitle'] != null)
            'subtitle': link(device, a['subtitle'], scope: scope),
        };
      default:
        throw const FormatException('不支持的操作');
    }
    return {};
  }

  Future<void> _local(HttpRequest q, Directory? web) async {
    final r = q.response;
    try {
      if (q.headers.value('host') != '127.0.0.1:${_loop!.port}' ||
          (q.headers.value('origin') != null &&
              q.headers.value('origin') != origin)) {
        r.statusCode = 403;
        return;
      }
      final parts = q.uri.pathSegments;
      if (parts.length == 2 && parts.first == 'draft') {
        final item = _drafts.values
            .where((d) => d.ticket == parts.last)
            .firstOrNull;
        if (item == null ||
            !_canChatWith(item.peer) ||
            (q.method != 'GET' && q.method != 'HEAD')) {
          r.statusCode = 404;
          return;
        }
        await _usingContent(() async {
          await _stream(q, id, item.name, attachment: await _draftCopy(item));
        });
        return;
      }
      if (parts.length == 2 && parts.first == 'attachment') {
        final item = _chatLinks[parts.last];
        if (item == null || (q.method != 'GET' && q.method != 'HEAD')) {
          r.statusCode = 404;
          return;
        }
        await _usingContent(() async {
          final file = await _chatPreviewFile(item.$1, item.$2);
          await _stream(q, id, p.basename(file.path), attachment: file);
        });
        return;
      }
      if (parts.isNotEmpty && parts.first == 'file') {
        final (device, path, scope) = _links[parts[1]]!;
        if (device == id) {
          _checkScope(scope);
          await _stream(q, device, path);
        } else {
          await _duringTransfer(() => _stream(q, device, path, scope: scope));
        }
        return;
      }
      if (web == null) {
        r.statusCode = 404;
        return;
      }
      if (q.uri.path == '/rpc') {
        if (q.method != 'POST' || q.headers.value('x-session') != secret) {
          r.statusCode = 403;
          return;
        }
        final input = await body(q, limit: 2 * 1024 * 1024);
        reply(r, await call(input['op'], input['args']));
        return;
      }
      final isFont = q.uri.path == '/system-font';
      final f = isFont
          ? File(p.join(Platform.environment['WINDIR']!, 'Fonts', 'msyh.ttc'))
          : File(
              await Share(
                web,
              ).resolve(q.uri.path == '/' ? 'index.html' : parts.join('/')),
            );
      if (!await f.exists()) {
        r.statusCode = 404;
        return;
      }
      r.headers
        ..set(
          'content-type',
          isFont
              ? 'font/ttc'
              : f.path.endsWith('.wasm')
              ? 'application/wasm'
              : lookupMimeType(f.path) ?? 'application/octet-stream',
        )
        ..set('referrer-policy', 'no-referrer')
        ..set(
          'content-security-policy',
          "default-src 'self'; script-src 'self' 'wasm-unsafe-eval' blob:; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; media-src 'self' blob:; worker-src 'self' blob:; object-src 'none'; frame-ancestors 'none'",
        );
      await r.addStream(f.openRead());
    } catch (e) {
      try {
        r.statusCode = 400;
        reply(r, {'error': message(e)});
      } catch (_) {}
    } finally {
      try {
        await r.close();
      } catch (_) {}
    }
  }
}
