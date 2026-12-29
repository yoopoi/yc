part of 'desk.dart';

extension _Chat on Desk {
  ChatStore get _store => _chats ?? (throw const FormatException('本机聊天存储不可用'));

  Future<void> _openChat(String location) async {
    final root = await Directory(location).create(recursive: true);
    _chatRoot = await root.resolveSymbolicLinks();
    if (await share.root.exists()) await _checkChatBoundary(share.root);
    final dir = Directory(p.join(_chatRoot!, 'Files'));
    if (await FileSystemEntity.isLink(dir.path)) {
      throw const FormatException('聊天目录不可用');
    }
    _chatFiles = Share(await dir.create());
    _chats = ChatStore(root);
    await _store.open();
  }

  // Browsing a shared parent must never expose the conversation database or
  // another contact's attachments to a paired device.
  Future<void> _checkChatBoundary(Directory root) async {
    final private = _chatRoot;
    if (private == null) return;
    final public = await root.resolveSymbolicLinks();
    if (p.equals(private, public) ||
        p.isWithin(private, public) ||
        p.isWithin(public, private)) {
      throw const FormatException('共享目录不能与聊天存储目录重叠');
    }
  }

  Share _storageFor(Json t) => t['chat'] == true ? _chatFiles : share;

  Future<void> _fileDirectory(String peer, String token) async {
    if (!validId(peer) || !validId(token)) throw const FormatException('无效的会话');
    for (final path in [peer, '$peer/$token']) {
      await Directory(await _chatFiles.resolve(path)).create();
    }
  }

  Future<File> _attachment(String peer, String token, String name) async {
    final row = _store.get(token, peer);
    if (row == null ||
        !validId(token) ||
        row['kind'] != 'file' ||
        row['mine'] != true ||
        row['name'] != name ||
        const {'error', 'declined', 'cancelled'}.contains(row['state'])) {
      throw const FormatException('此附件不可用');
    }
    if (_waitingForForward(row)) {
      // Use the existing transient retry path. The preceding message will
      // also wake this offer as soon as the recipient has seen it.
      throw const HttpException('等待上一条消息发送');
    }
    return _chatContent(row);
  }

  // A shared system attachment has one private copy on the sending device.
  // Only locally authored SQLite rows can hold this reference. The wire ID
  // remains independent per recipient, and is always checked before lookup.
  Future<File> _chatContent(Json row) async {
    final ref = row['mine'] == true ? row['localAttachment'] : null;
    final peer = ref == null ? row['peer'] : id;
    final token = ref ?? row['id'];
    if (!validId(peer) || !validId(token)) {
      throw const FormatException('附件无效');
    }
    return File(
      await _chatFiles.resolve('$peer/$token/${checkedName(row["name"])}'),
    );
  }

  String _text(dynamic text) {
    if (text is! String ||
        text.trim().isEmpty ||
        text.contains('\u0000') ||
        text.length > 8000) {
      throw const FormatException('消息不能为空，最多 8000 个字符');
    }
    return text;
  }

  void _receiveText(String from, Json a) {
    if (!validId(a['id'])) throw const FormatException('消息无效');
    _store.put({
      'peer': from,
      'id': a['id'],
      'at': now,
      'mine': false,
      'kind': 'text',
      'text': _text(a['text']),
      'state': 'received',
      'read': false,
    });
  }

  Json _outgoingTextRow(String peer, String text) => {
    'id': randomKey(),
    'peer': peer,
    'at': now,
    'mine': true,
    'kind': 'text',
    'text': text,
    'state': peer == id ? 'sent' : 'sending',
    'read': true,
  };

  void _resetTextRetry(String peer) {
    _chatRetries.remove(peer)?.cancel();
    _chatDelays.remove(peer);
  }

  void _pauseTextQueue() {
    for (final timer in _chatRetries.values) {
      timer.cancel();
    }
    _chatRetries.clear();
    _chatDelays.clear();
  }

  // A status transition, a new message or the preceding attachment wakes one
  // recipient. Offline queues need no timer. Temporary errors while still
  // connected use one bounded backoff timer per recipient.
  void _flushTexts([String? only]) {
    if (!active || _stopping || _chats == null) return;
    for (final peer in only == null ? trusted.keys.toList() : [only]) {
      if (_sendingText.contains(peer) ||
          _chatRetries.containsKey(peer) ||
          !trusted.containsKey(peer) ||
          peers[peer]?['online'] != true) {
        continue;
      }
      final row = _store.nextText(peer);
      if (row == null || _waitingForForward(row)) continue;
      _sendingText.add(peer);
      unawaited(_pushText(peer, row));
    }
  }

  Future<void> _pushText(String peer, Json row) async {
    final grant = trusted[peer];
    var again = false;
    try {
      await remote(peer, 'chat', {'id': row['id'], 'text': row['text']});
      _chats?.update(row['id'], peer, {'state': 'sent'});
      again = true;
    } catch (e) {
      if (!_temporary(e)) {
        _chats?.update(row['id'], peer, {'state': 'error'});
        again = true;
      }
    } finally {
      _sendingText.remove(peer);
      if (again || !identical(grant, trusted[peer])) {
        _resetTextRetry(peer);
        if (row['forwarded'] == true) _wakeForward(peer, row['id']);
        _flushTexts(peer);
      } else if (active && !_stopping && peers[peer]?['online'] == true) {
        final seconds = _chatDelays[peer] ?? 1;
        _chatDelays[peer] = (seconds * 2).clamp(1, 16);
        _chatRetries[peer] = Timer(Duration(seconds: seconds), () {
          _chatRetries.remove(peer);
          _flushTexts(peer);
        });
      }
    }
  }

  void _forgetChat(String peer) {
    if (_chats == null) return;
    _resetTextRetry(peer);
    _store.failPendingTexts(peer);
    for (final o in _offers.where((o) => o['from'] == peer)) {
      _markOffer(o, 'cancelled');
    }
  }

  void _restoreChat() {
    if (_chats == null) return;
    _finishChatImport();
    if (_offers.isEmpty && _tasks.isEmpty) return;
    _store.restoreTransfers(() {
      for (final o in _offers.where((o) => o['chat'] == true)) {
        _inboxFile(o);
      }
      for (final t in _tasks.where((t) => t['chat'] == true)) {
        _syncFileMessage(t);
      }
    });
  }

  void _inboxFile(Json offer) {
    _store.put({
      'id': offer['receipt'],
      'peer': offer['from'],
      'at': offer['at'],
      'mine': false,
      'kind': 'file',
      'name': offer['name'],
      'size': offer['size'],
      'time': offer['time'],
      'state': 'waiting',
      'read': false,
    });
  }

  void _markOffer(Json offer, String state) {
    if (offer['chat'] == true) {
      _chats?.update(offer['receipt'], offer['from'], {'state': state});
    }
  }

  String _fileState(Json task) =>
      task['state'] == 'waiting' && task['accepted'] == true
      ? 'running'
      : task['state'];

  void _syncFileMessage(Json t) {
    if (t['chat'] != true || _chats == null) return;
    final mine = t['outgoing'] == true;
    final String peer = mine ? t['to'] : t['from'];
    final String mid = mine ? t['key'] : t['receipt'];
    _store.update(mid, peer, {
      'state': _fileState(t),
      'key': t['key'],
      // Received files have a new filesystem timestamp. Keep the verified
      // content identity even after the transfer is removed from history.
      if (!mine && t['state'] == 'complete') 'digest': ?t['digest'],
    });
    if (mine &&
        t['forwarded'] == true &&
        (!_activeTask(t) || t['sent'] == true || t['accepted'] == true)) {
      _wakeForward(peer, mid);
      _flushTexts(peer);
    }
  }

  // Index only the visible page. A transfer queue can be much longer than
  // the page. Keep the newest match, with IDs scoped by peer and direction.
  List<Json> _presentPage(Iterable<Json> entries) {
    final page = <Json>[];
    final outgoing = <(String, String), Json>{};
    final incoming = <(String, String), Json>{};
    final pending = <(String, String), Json>{};
    for (final entry in entries) {
      if (entry['kind'] != 'file') {
        page.add(entry);
        continue;
      }
      final row = Json.from(entry);
      page.add(row);
      final key = (row['peer'] as String, row['id'] as String);
      (row['mine'] == true ? outgoing : incoming)[key] = row;
      if (_offers.isNotEmpty) pending[key] = row;
    }
    for (final task in _tasks) {
      if (outgoing.isEmpty && incoming.isEmpty) break;
      if (task['chat'] != true) continue;
      final row = task['outgoing'] == true
          ? outgoing.remove((task['to'], task['key']))
          : incoming.remove((task['from'], task['receipt']));
      if (row == null) continue;
      row.addAll({
        'key': task['key'],
        'state': _fileState(task),
        'done': task['done'],
        'total': task['total'],
        'speed': task['speed'] ?? 0,
        'resumedAt': ?task['resumedAt'],
      });
    }
    for (final offer in _offers) {
      if (pending.isEmpty) break;
      if (offer['chat'] != true) continue;
      final row = pending.remove((offer['from'], offer['receipt']));
      if (row != null) row['offer'] = offer['offer'];
    }
    return page;
  }

  Json _outgoingFileRow(
    String peer,
    String token,
    Json item, {
    String? localAttachment,
  }) => {
    'id': token,
    'peer': peer,
    'at': now,
    'mine': true,
    'kind': 'file',
    'name': item['name'],
    'size': item['size'],
    'time': item['time'],
    if (peer != id) 'key': token,
    'localAttachment': ?localAttachment,
    'forwardAfter': ?item['forwardAfter']?[peer],
    'state': peer == id ? 'complete' : 'waiting',
    'read': true,
  };

  bool _canChatWith(String peer) => peer == id || trusted.containsKey(peer);

  Future<String> _sendAttachment(
    String peer,
    String batch,
    Json item, {
    Share? staging,
    DropSource? dropped,
  }) async {
    final token = randomKey();
    final time = await _copyAttachment(
      peer,
      token,
      item,
      staging: staging,
      dropped: dropped,
    );
    _store.put(_outgoingFileRow(peer, token, {...item, 'time': time}));
    if (peer == id) return token;
    final task = _outgoing(peer, {
      ...item,
      'path': item['name'],
      'time': time,
    }, batch);
    task.addAll({'chat': true, 'key': token});
    await _commitJobs([task]);
    unawaited(_dispatch(task));
    return token;
  }

  // A multi-file selection shares the draft journal. No network offers or
  // visible rows are published until every immutable copy is ready.
  Future<void> _sendAttachments(
    String peer,
    List<(DropSource?, Json)> sources, {
    Share? staging,
  }) async {
    if (sources.isEmpty) return;
    if (sources.length == 1) {
      final (dropped, item) = sources.single;
      await _sendAttachment(
        peer,
        randomKey(),
        item,
        staging: staging,
        dropped: dropped,
      );
      return;
    }
    if (!_canChatWith(peer)) throw const FormatException('设备已取消配对');
    final grant = trusted[peer];
    final files = [
      for (final (_, item) in sources)
        _DraftFile(peer, {...item, 'path': item['name']}),
    ];
    _store.reserveDrafts(peer, {
      for (final file in files) file.token: file.name,
    });
    try {
      for (var i = 0; i < sources.length; i++) {
        final (dropped, item) = sources[i];
        final file = files[i];
        file.item['time'] = await _copyAttachment(
          peer,
          file.token,
          item,
          staging: staging,
          dropped: dropped,
        );
        if (_stopping || !identical(grant, trusted[peer])) {
          throw const FormatException('会话已变更，请重新选择设备');
        }
      }
      await _publishDraft(peer, files, null);
    } catch (_) {
      await _chats?.discardDrafts([for (final file in files) file.token]);
      rethrow;
    }
  }

  Future<int> _copyAttachment(
    String peer,
    String token,
    Json item, {
    Share? staging,
    DropSource? dropped,
  }) async {
    if (item['dir']) throw const FormatException('聊天仅支持发送文件');
    await _fileDirectory(peer, token);
    final source = File(
      await (dropped ?? staging ?? share).resolve(item['path']),
    );
    final target = '$peer/$token/${item['name']}';
    final stat = await source.stat();
    if (stat.size != item['size'] ||
        stat.modified.millisecondsSinceEpoch != item['time'] ||
        stat.type != FileSystemEntityType.file) {
      throw const FormatException('源文件已更改，请重新选择');
    }
    // Take an immutable copy. A later move in Explorer must not change what
    // the recipient downloads, or give them access to a replacement file.
    if (staging == null) {
      await _chatFiles.write(target, source.openRead(), stat.size);
    } else {
      await source.rename(await _chatFiles.resolve(target));
    }
    final saved = File(await _chatFiles.resolve(target));
    final time = (await saved.lastModified()).millisecondsSinceEpoch;
    if (!_canChatWith(peer)) throw const FormatException('设备已取消配对');
    return time;
  }

  Future<File> _chatPreviewFile(String peer, String token) async {
    if (!validId(peer) || !validId(token)) throw const FormatException('附件无效');
    final row = _store.get(token, peer);
    if (row == null ||
        row['kind'] != 'file' ||
        row['mine'] != true && row['state'] != 'complete') {
      throw const FormatException('附件尚未接收');
    }
    final file = await _chatContent(row);
    if (!await file.exists()) throw const FormatException('文件已移动或删除');
    return file;
  }

  Json _forwardSource(String peer, dynamic token) {
    if (!validId(token) || !_canChatWith(peer)) {
      throw const FormatException('无法转发此会话的消息');
    }
    final row = _store.get(token, peer);
    if (row == null || row['deleted'] == true) {
      throw const FormatException('原消息已删除或不存在');
    }
    final mine = row['mine'] == true;
    final state = row['state'];
    if (row['kind'] == 'text') {
      if (mine ? state == 'sent' || state == 'sending' : state == 'received') {
        return row;
      }
    } else if (row['kind'] == 'file' &&
        (state == 'complete' || mine && _live.contains(state))) {
      return row;
    }
    throw const FormatException('消息不可用或附件尚未接收完成');
  }

  // Text and attachments have independent durable queues. Link successive
  // messages per recipient so one queue cannot overtake the other on restart.
  // A file only needs to be offered, not downloaded, before the next message.
  bool _waitingForForward(Json row) {
    final after = row['forwardAfter'];
    if (after == null) return false;
    final peer = row['peer'];
    final previous = _store.get(after, peer);
    if (previous == null || previous['mine'] != true) return false;
    if (previous['kind'] == 'text') return previous['state'] == 'sending';
    return _tasks.any(
      (t) =>
          t['key'] == after &&
          t['to'] == peer &&
          t['sent'] != true &&
          t['accepted'] != true &&
          _activeTask(t),
    );
  }

  void _wakeForward(String peer, String previous) {
    if (!active ||
        _stopping ||
        _resending.contains(peer) ||
        peers[peer]?['online'] != true) {
      return;
    }
    final task = _tasks
        .where(
          (t) =>
              t['to'] == peer &&
              t['forwardAfter'] == previous &&
              t['state'] == 'reconnecting',
        )
        .firstOrNull;
    if (task != null) unawaited(_dispatch(task));
  }

  Future<String?> _queueForward(
    Json row,
    Set<String> targets,
    Map<String, String>? previous,
  ) async {
    if (targets.isEmpty) return null;
    if (row['kind'] == 'text') {
      final text = _text(row['text']);
      final rows = <Json>[
        for (final key in targets)
          {
            ..._outgoingTextRow(key, text),
            if (previous != null && key != id) 'forwarded': true,
            'forwardAfter': ?previous?[key],
          },
      ];
      _store.putBatch(rows);
      for (final sent in rows) {
        if (sent['peer'] != id) previous?[sent['peer']] = sent['id'];
      }
      for (final key in targets) {
        if (key != id) _flushTexts(key);
      }
      return null;
    }
    // System shares and forwards use the same crash-recovery journal.
    if (_processingShares) throw const FormatException('文件正在处理，请稍后重试');
    _processingShares = true;
    try {
      final result = await _sendToChats(
        [
          {
            'name': row['name'],
            'size': row['size'],
            'dir': false,
            'forwardAfter': ?previous,
          },
        ],
        targets,
        forwarded: row,
      );
      final batch = result['batch'];
      if (previous != null) {
        for (final task in _tasks.where((t) => t['batch'] == batch)) {
          previous[task['to']] = task['key'];
        }
      }
      return batch;
    } finally {
      _processingShares = false;
    }
  }

  Future<Json> _forwardChat(String peer, Json args) async {
    // Only the local conversation and message IDs select content. Never use
    // caller-provided text, paths, file metadata or attachment references.
    final multiple = args.containsKey('ids');
    final selection = multiple ? args['ids'] : [args['id']];
    if (multiple && args.containsKey('id') ||
        selection is! List ||
        selection.isEmpty ||
        selection.length > 100 ||
        !selection.every(validId)) {
      throw const FormatException('请选择 1 到 100 条消息');
    }
    final devices = args['devices'];
    if (devices is! List ||
        devices.isEmpty ||
        devices.length > 512 ||
        !devices.every(validId)) {
      throw const FormatException('请选择 1 到 512 台接收设备');
    }
    final ids = Set<String>.from(selection);
    final requested = Set<String>.from(devices);
    if (ids.length * requested.length > 512) {
      throw const FormatException('一次最多转发 512 份消息，请减少消息或设备数量');
    }
    final source = trusted[peer];
    final grants = {for (final key in requested) key: trusted[key]};
    // Include missing IDs at the end so each gets a failure result.
    final ordered = ids.length == 1
        ? ids
        : (_store.orderedIds(peer, ids).toSet()..addAll(ids));
    final previous = ids.length > 1 ? <String, String>{} : null;
    final results = <Json>[];
    var count = 0, saved = 0;
    String? singleBatch;
    for (final token in ordered) {
      final targets = requested
          .where(
            (key) => _canChatWith(key) && identical(grants[key], trusted[key]),
          )
          .toSet();
      String? error, batch;
      try {
        if (!identical(source, trusted[peer])) {
          throw const FormatException('原会话已变更，请重新选择');
        }
        final row = _forwardSource(peer, token);
        batch = await _queueForward(row, targets, previous);
        if (ids.length == 1) singleBatch = batch;
        count += targets.length;
        if (targets.contains(id)) saved++;
      } on Exception catch (e) {
        if (!multiple) rethrow;
        error = message(e);
      }
      for (final key in requested) {
        final failure = targets.contains(key) ? error : '设备未配对或已取消配对';
        results.add({
          'id': token,
          'device': key,
          'ok': failure == null,
          'error': ?failure,
          if (failure == null) 'batch': ?batch,
        });
      }
    }
    return {
      'count': count,
      'failed': results.length - count,
      'saved': saved,
      'batch': ?singleBatch,
      'results': results,
    };
  }

  Future<Json> _dropChatFiles(String peer, Json a) async {
    final token = a['token'];
    if (!_chatActions.contains(ChatFileAction.drop) ||
        token is! String ||
        !_dropToken.hasMatch(token)) {
      throw const FormatException('拖入凭据无效');
    }
    final claimed = await native('claimDrop', {'token': token});
    if (claimed is! List || claimed.isEmpty || claimed.length > 40) {
      throw const FormatException('请一次拖入 1 到 40 个本地文件');
    }
    final sources = <(DropSource, Json)>[];
    for (final source in claimed) {
      if (source is! String) throw const FormatException('拖入路径无效');
      final file = DropSource(source);
      _checkDropBoundary(source);
      final item = await file.describe();
      if (item['dir'] == true) {
        throw const FormatException('请先压缩文件夹，再将压缩包拖到聊天中');
      }
      sources.add((file, item));
    }
    await _duringTransfer(() => _sendAttachments(peer, sources));
    return {'count': sources.length};
  }

  Future<Json> _chatRpc(String op, String peer, Json a) async {
    if (!validId(peer)) throw const FormatException('请选择会话设备');
    if (_chats == null) throw const FormatException('本机聊天存储不可用');
    if (op == 'chatSearch') {
      // The caller can narrow the scope, but cannot supply its own list
      // of allowed conversations. A paired device can be offline.
      final grants = <String, dynamic>{id: null, ...trusted};
      final page = await _store.search(a, grants.keys.toSet());
      return {
        ...page,
        'messages': _presentPage([
          for (final Json row in page['messages'])
            if (_canChatWith(row['peer']) &&
                identical(grants[row['peer']], trusted[row['peer']]))
              row,
        ]),
      };
    }
    if (op == 'chatList') {
      if (!_canChatWith(peer)) {
        return {'messages': <Json>[], 'newer': false};
      }
      final before = a['before'], after = a['after'];
      if (before != null && !validId(before) ||
          after != null && !validId(after)) {
        throw const FormatException('分页位置无效');
      }
      final rows = _store.list(
        peer,
        before: before,
        after: after,
        limit: after == null ? 100 : 101,
      );
      if (before == null && after == null) _store.read(peer);
      return {
        'messages': _presentPage([
          for (final row in rows.take(100)) {'favorite': false, ...row},
        ]),
        'newer': after != null && rows.length > 100,
      };
    }
    if (!_canChatWith(peer)) throw const FormatException('请先配对设备');
    if (op == 'chatLocate' || op == 'chatFavorite') {
      final token = a['id'];
      if (!validId(token)) throw const FormatException('消息无效');
      if (op == 'chatFavorite') {
        final value = a['value'];
        if (value is! bool) throw const FormatException('请选择收藏状态');
        _store.setFavorite(peer, token, value);
        return {'favorite': value};
      }
      final page = _store.locate(peer, token);
      return {
        ...page,
        'messages': _presentPage([
          for (final Json row in page['messages']) {'favorite': false, ...row},
        ]),
      };
    }
    if (op == 'chatOpen' ||
        op == 'chatPreview' ||
        op == 'chatReveal' ||
        op == 'chatUsed') {
      if (op == 'chatReveal' && !_chatActions.contains(ChatFileAction.reveal)) {
        throw const FormatException('此设备不支持在文件管理器中显示附件');
      }
      final token = a['id'];
      if (!validId(token)) throw const FormatException('附件无效');
      final file = await _chatPreviewFile(peer, token);
      if (!_canChatWith(peer)) throw const FormatException('设备已取消配对');
      if (op == 'chatUsed') {
        _store.markUsed(peer, token, now);
        return {};
      }
      if (op == 'chatPreview') {
        final length = await file.length();
        if (a['record'] != false) _store.markUsed(peer, token, now);
        final ticket = randomKey();
        if (_chatLinks.length >= 80) _chatLinks.remove(_chatLinks.keys.first);
        _chatLinks[ticket] = (peer, token);
        return {
          'url': '$origin/attachment/$ticket',
          'name': p.basename(file.path),
          'size': length,
        };
      }
      await native(op == 'chatReveal' ? 'revealChatFile' : 'open', {
        'path': file.path,
      });
      _chats?.markUsed(peer, token, now);
      return {};
    }
    if (op == 'chatForward') return _forwardChat(peer, a);
    if (op == 'chatDrop') return _dropChatFiles(peer, a);
    if (op == 'chatRetry') {
      final token = a['id'];
      if (!validId(token)) throw const FormatException('消息无效');
      final row = _store.get(token, peer);
      if (peer == id ||
          row == null ||
          row['mine'] != true ||
          row['kind'] != 'text' ||
          row['state'] != 'error') {
        throw const FormatException('只能重试发送失败的文本');
      }
      _store.update(token, peer, {'state': 'sending'});
      _flushTexts(peer);
      return {'id': token};
    }
    if (op == 'chatImport') {
      final batch = randomKey();
      await Directory(await _chatFiles.resolve('Import')).create();
      final temp = await Directory(
        await _chatFiles.resolve('Import/$batch'),
      ).create();
      final staging = Share(temp);
      try {
        await native('import', {'dir': temp.path});
        final items = await staging.list('');
        if (items.length > 40) throw const FormatException('一次最多发送 40 个文件');
        await _duringTransfer(
          () => _sendAttachments(peer, [
            for (final item in items) (null, item),
          ], staging: staging),
        );
        return {'count': items.length};
      } finally {
        // The picker writes private temporary copies, never the originals.
        await for (final entry in temp.list(followLinks: false)) {
          if (entry is File) await entry.delete();
        }
        if (await temp.list().isEmpty) await temp.delete();
      }
    }
    if (a['items'] != null) {
      final items = [for (final row in a['items']) normalize(Json.from(row))];
      if (items.isEmpty || items.length > 40) {
        throw const FormatException('请选择 1 到 40 个文件');
      }
      await _duringTransfer(
        () => _sendAttachments(peer, [for (final item in items) (null, item)]),
      );
      return {'count': items.length};
    }
    final row = _outgoingTextRow(peer, _text(a['text']));
    _store.put(row);
    if (peer != id) _flushTexts(peer);
    return {'id': row['id']};
  }
}
