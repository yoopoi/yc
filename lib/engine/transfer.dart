part of 'desk.dart';

const _live = {'waiting', 'running', 'reconnecting'};
const _finalStates = {'complete', 'declined', 'error', 'cancelled'};
const _offerLifetime = Duration(minutes: 10);
const _inboxLimit = 40;
const _inboxFull = '对方有太多未处理的请求';

extension _Tasks on Desk {
  bool _activeTask(Json t) => _live.contains(t['state']);
  bool _localCopy(Json t) =>
      t['from'] == id && t['to'] == id && t['outgoing'] != true;

  bool _readyCopy(Json t) =>
      t['state'] == 'waiting' && (_retry[t['key']] ?? 0) <= now;

  // The queue and unacknowledged control messages share the encrypted settings
  // transaction. Byte offsets always come from the receiver's file journal.
  void _restoreTransfers() {
    _tasks.addAll(List<Json>.from(settings['transfers'] ?? []));
    _offers.addAll(List<Json>.from(settings['offers'] ?? []));
    _outbox.addAll(Map<String, Json>.from(settings['outbox'] ?? {}));
    settings['transfers'] = _tasks;
    settings['offers'] = _offers;
    settings['outbox'] = _outbox;
    for (final task in _tasks.where(_activeTask)) {
      _disconnected(task);
    }
    _expireOffers();
  }

  void _saveSoon() {
    if (_stopping || _saveTimer?.isActive == true) return;
    _saveTimer = Timer(const Duration(seconds: 2), () {
      unawaited(
        persist().catchError((Object _) {
          _saveSoon();
        }),
      );
    });
  }

  void _track(Json task) {
    _tasks.insert(0, task);
    _trim();
  }

  void _trim() {
    if (_tasks.length <= 100) return;
    // While any recipient is active, retain the entire batch so its totals
    // cannot shrink when another device finishes or history is cleared.
    final retained = _tasks
        .where(_activeTask)
        .map((e) => e['batch'])
        .nonNulls
        .toSet();
    // A batch spanning the history limit should not suddenly display a
    // smaller number of transferred files when the next copy starts.
    retained.addAll(_tasks.take(100).map((e) => e['batch']).nonNulls);
    for (var i = _tasks.length - 1; i >= 100; i--) {
      if (!_activeTask(_tasks[i]) && !retained.contains(_tasks[i]['batch'])) {
        _tasks.removeAt(i);
      }
    }
  }

  void _clearFinished() {
    final batches = _tasks
        .where(_activeTask)
        .map((e) => e['batch'])
        .nonNulls
        .toSet();
    _tasks.removeWhere((t) => !_activeTask(t) && !batches.contains(t['batch']));
  }

  void _expireOffers() {
    final cutoff = now - _offerLifetime.inMilliseconds;
    _offers.removeWhere((o) {
      if (o['at'] >= cutoff) return false;
      _markOffer(o, 'error');
      return true;
    });
    _withdrawn.removeWhere((_, at) => at < cutoff);
    for (final t in _tasks) {
      if (t['outgoing'] == true &&
          t['accepted'] != true &&
          t['sent'] == true &&
          _activeTask(t) &&
          (t['sentAt'] ?? t['at']) < cutoff) {
        // A manual approval may have happened just before a long outage.
        // Ask for its status on reconnect without creating another offer.
        if (t['approvalPending'] == true) {
          t.remove('sent');
          _disconnected(t);
          _syncFileMessage(t);
          _saveSoon();
          continue;
        }
        t.addAll({'state': 'error', 'error': '等待对方确认超时', 'speed': 0});
        _syncFileMessage(t);
        _saveSoon();
        if (t['sharedRef'] != null) unawaited(_collectShares());
      }
    }
  }

  // Auto-receive follows the same journal and conflict checks as a manual
  // acceptance. A failed preflight leaves the request available for review.
  Future<Json> _acceptAutomatically(Json offer) async {
    final peer = offer['from'];
    if (offer['chat'] == true) {
      _offers.remove(offer);
      final task = await _startTransfer(peer, offer, id, '', offer: offer);
      // A persisted copy is accepted even before a worker becomes available.
      // Convey that in-band if the separate receipt cannot get back to us.
      return {'state': _activeTask(task) ? 'waiting' : task['state']};
    }
    try {
      final result = await _dropTransfer({
        'ask': true,
        'to': id,
        'items': [
          {...offer, 'device': peer},
        ],
      }, offer: offer);
      if (result['pending'] != null) {
        await _resolveDrop({
          'pending': result['pending'],
          'choices': {
            for (final conflict in result['conflicts'])
              '${conflict['index']}': 'keep',
          },
        });
      }
    } catch (_) {
      if (_offers.contains(offer)) await persist();
    }
    return {};
  }

  void _watchTransfers() {
    if (_stopping ||
        !active ||
        _watch?.isActive == true ||
        (!_tasks.any(_activeTask) && _outbox.isEmpty)) {
      return;
    }
    _watch = Timer.periodic(const Duration(seconds: 1), (timer) {
      _expireOffers();
      if (_stopping ||
          !active ||
          (!_tasks.any(_activeTask) && _outbox.isEmpty)) {
        timer.cancel();
        return;
      }
      for (final key in _outbox.keys.toList()) {
        if (peers[_outbox[key]?['peer']]?['online'] == true) {
          unawaited(_deliver(key));
        }
      }
      final sending = <String, List<Json>>{};
      for (final t in _tasks.where(_activeTask).toList().reversed) {
        final String key = t['key'];
        if (_workers.containsKey(key)) continue;
        // A local tab or Explorer copy only needs the disk, even when a
        // selected USB/Bluetooth adapter is missing after a restart.
        if (_localCopy(t)) {
          if (_readyCopy(t)) _launch(t);
          continue;
        }
        if (server == null) continue;
        if (t['outgoing'] == true) {
          final String to = t['to'];
          if (t['state'] == 'waiting' &&
              t['accepted'] == true &&
              peers[to]?['online'] != true &&
              now - (t['updated'] ?? 0) > 2500) {
            _disconnected(t);
          }
          if (!_retryingOffer(t) || peers[to]?['online'] != true) {
            continue;
          }
          if (t['sent'] == true || t['accepted'] == true) {
            t['state'] = 'waiting';
          } else if ((_retry[key] ?? 0) <= now && !_resending.contains(to)) {
            (sending[to] ??= []).add(t);
          }
          continue;
        }
        if (t['state'] != 'reconnecting' || (_retry[key] ?? 0) > now) continue;
        final endpoints = {t['from'], t['to']}..remove(id);
        if (endpoints.every((x) => peers[x]?['online'] == true)) _launch(t);
      }
      for (final entry in sending.entries) {
        unawaited(_resumeOffers(entry.key, entry.value));
      }
    });
  }

  // Waiting for approval capacity is not a network outage. Only retry
  // unsent jobs that were deferred, never a fresh batch or a pending offer.
  bool _retryingOffer(Json t) =>
      t['state'] == 'reconnecting' ||
      (t['state'] == 'waiting' &&
          t['sent'] != true &&
          t['accepted'] != true &&
          _retry.containsKey(t['key']));

  bool _offerWindowFull(String peer) {
    var pending = 0, copies = 0;
    for (final t in _tasks) {
      if (t['to'] != peer || t['outgoing'] != true || !_activeTask(t)) continue;
      if (t['accepted'] == true) {
        if (++copies >= 24) return true;
      } else if (t['sent'] == true && ++pending >= _inboxLimit) {
        return true;
      }
    }
    return false;
  }

  // The watchdog only discovers work. Drain each peer's backlog in order
  // without imposing a one-second delay between successful offers.
  Future<void> _resumeOffers(String peer, List<Json> jobs) async {
    if (!_resending.add(peer)) return;
    final generation = _generation;
    try {
      for (final task in jobs) {
        // A manual decision frees an inbox slot immediately. Status queries
        // do not create invitations and must work even when the inbox is full.
        if (task['approvalPending'] != true && _offerWindowFull(peer)) {
          final slot = _offerSlots[peer] = Completer<void>();
          try {
            await slot.future.timeout(const Duration(seconds: 1));
          } on TimeoutException {
            break;
          } finally {
            _offerSlots.remove(peer);
          }
        }
        if (_stopping ||
            !active ||
            _generation != generation ||
            peers[peer]?['online'] != true) {
          break;
        }
        if (!_retryingOffer(task)) continue;
        await _dispatch(task);
        if (_retryingOffer(task)) break;
      }
    } finally {
      _resending.remove(peer);
    }
  }

  bool _temporary(Object e) {
    if (e is SocketException ||
        e is HttpException ||
        e is TlsException ||
        e is TimeoutException ||
        e is ResumeBusy) {
      return true;
    }
    if (e is FormatException) {
      return e.message.startsWith('中继') ||
          e.message.startsWith('回连') ||
          const {
            '设备连接已暂停',
            '来源地址不可用',
            '未找到可用的中继路由',
            '对端不可用或中继未开启',
            '传输中断，请重试',
          }.contains(e.message);
    }
    return false;
  }

  void _disconnected(Json t) {
    if (t['outgoing'] == true && t['accepted'] != true && t['sent'] == true) {
      return;
    }
    t.addAll({'state': _localCopy(t) ? 'waiting' : 'reconnecting', 'speed': 0});
    _samples.remove(t['key']);
    _retry[t['key']] = now + 450;
  }

  void _speed(Json t, int position) {
    final String key = t['key'];
    final sample = _samples[key];
    if (sample == null || position < sample.$2) {
      _samples[key] = (now, position);
      t['speed'] = 0;
    } else if (now - sample.$1 >= 500) {
      t['speed'] = ((position - sample.$2) * 1000) ~/ (now - sample.$1);
      _samples[key] = (now, position);
    }
    t['done'] = position;
  }

  Json _outgoing(String target, Json item, String batch) {
    final t = <String, dynamic>{
      ...normalize(item),
      'key': randomKey(),
      'batch': batch,
      'outgoing': true,
      'from': id,
      'to': target,
      'folder': '',
      'at': now,
      'state': 'waiting',
      'done': 0,
      'total': item['dir'] == true ? 0 : item['size'],
    };
    _track(t);
    return t;
  }

  Future<void> _commitJobs(Iterable<Json> jobs) async {
    try {
      await persist();
    } catch (_) {
      for (final job in jobs) {
        _tasks.remove(job);
        job['state'] = 'error';
        _syncFileMessage(job);
      }
      rethrow;
    }
  }

  Future<void> _sendBatch(List<Json> tasks) async {
    for (final t in tasks) {
      await _dispatch(t);
    }
  }

  void _waitForInbox(Json task) {
    task['state'] = 'waiting';
    _retry[task['key']] = now;
    _watchTransfers();
  }

  Future<void> _dispatch(Json t, {bool propagate = false}) async {
    if (!_activeTask(t) ||
        _stopping ||
        _workers.containsKey(t['key']) ||
        t['sent'] == true ||
        t['accepted'] == true) {
      return;
    }
    if (trusted.containsKey(t['to']) &&
        (!active || server == null || peers[t['to']]?['online'] != true)) {
      _disconnected(t);
      _syncFileMessage(t);
      _watchTransfers();
      _saveSoon();
      return;
    }
    if (t['approvalPending'] != true && (_inboxRetry[t['to']] ?? 0) > now) {
      _waitForInbox(t);
      return;
    }
    final run = _sendOffer(t);
    _retry.remove(t['key']);
    _workers[t['key']] = run;
    _watchTransfers();
    try {
      await run;
    } catch (e) {
      if (!_activeTask(t) || t['accepted'] == true) return;
      if (e is FormatException && e.message == _inboxFull) {
        // Other devices can also occupy the inbox. Back off the entire peer
        // until a decision arrives or a slot freed by another sender is due.
        _inboxRetry[t['to']] = now + 3000;
        _waitForInbox(t);
      } else if (_temporary(e)) {
        _disconnected(t);
      } else {
        t.addAll({'state': 'error', 'error': message(e)});
        if (propagate) rethrow;
      }
    } finally {
      _workers.remove(t['key']);
      _syncFileMessage(t);
      _saveSoon();
      if (t['sharedRef'] != null && !_activeTask(t)) {
        unawaited(_collectShares());
      }
    }
  }

  Future<void> _sendOffer(Json t) async {
    final path = t['chat'] == true
        ? (await _attachment(t['to'], t['key'], t['name'])).path
        : t['sharedRef'] != null
        ? (await _offeredFile(t['to'], t['path']))!.path
        : await share.resolve(t['path']);
    final info = await FileStat.stat(path);
    if (info.type !=
            (t['dir']
                ? FileSystemEntityType.directory
                : FileSystemEntityType.file) ||
        (!t['dir'] &&
            (info.size != t['size'] ||
                info.modified.millisecondsSinceEpoch != t['time']))) {
      throw const FormatException('源文件已更改，请重新选择');
    }
    if (!_activeTask(t)) return;
    final response = await remote(t['to'], 'offer', {
      ...normalize(t),
      'receipt': t['key'],
      if (t['chat'] == true) 'chat': true,
      if (t['approvalPending'] == true) 'checkOnly': true,
    });
    t['sentAt'] = now;
    t['sent'] = true;
    if (t['chat'] == true && _activeTask(t)) {
      final state = response['state'];
      // A replay can find a finished transfer even after its receipt and
      // transfer history have been cleared. Do not download it a second time.
      if (_finalStates.contains(state)) {
        return _applyReceipt(t['to'], {
          'key': t['key'],
          'state': state,
          'total': t['size'],
          'done': state == 'complete' ? t['size'] : t['done'],
        });
      }
      if (state == 'waiting' && t['accepted'] != true) {
        t['accepted'] = true;
        t['state'] = 'waiting';
        t['updated'] = now;
      } else if (state == 'pending' && t['accepted'] != true) {
        t['approvalPending'] = true;
      }
    }
    if (_activeTask(t) && t['accepted'] != true) t['state'] = 'waiting';
  }

  Json get _withdrawn => settings['withdrawn'] ??= <String, dynamic>{};
  Json? _knownOffer(String peer, String token, Json item, bool chat) {
    if (_withdrawn.containsKey('$peer/$token')) return {'state': 'cancelled'};
    bool matches(Json row) => row['from'] == peer && row['receipt'] == token;
    bool sameFile(Json row) =>
        row['name'] == item['name'] &&
        row['size'] == item['size'] &&
        row['time'] == item['time'];
    const conflict = FormatException('文件邀请与原始消息不匹配');
    final pending = _offers.where(matches).firstOrNull;
    final task = _tasks.where(matches).firstOrNull;
    final known = pending ?? task;
    if (known != null) {
      if ((known['chat'] == true) != chat) throw conflict;
      if (!chat) return {};
      if (!sameFile(known)) throw conflict;
      if (task == null) return {'state': 'pending'};
      if (task['outgoing'] == true || task['to'] != id) throw conflict;
      return {'state': _activeTask(task) ? 'waiting' : task['state']};
    }
    final row = (chat ? _store : _chats)?.get(token, peer);
    if (row != null) {
      if (!chat ||
          row['kind'] != 'file' ||
          row['mine'] != false ||
          !sameFile(row)) {
        throw conflict;
      }
      if (_finalStates.contains(row['state'])) return {'state': row['state']};
      if (!_live.contains(row['state'])) throw const FormatException('文件消息无效');
      // SQLite can precede the settings commit. An identical replay must
      // rebuild a missing queue entry, preserving the immutable message row.
    }
    final receipt = _outbox['receipt/$peer/$token'];
    if (receipt != null) return {'state': receipt['data']['state']};
    return null;
  }

  // File offers and terminal receipts keep their durability barrier: the
  // receiver cannot discard its retry journal before this save succeeds.
  // Group closely spaced receipt updates when replaying a large queue.
  Future<void> _persistReceipt(Json task) {
    if (_stopping || task['chat'] != true || _tasks.length <= 100) {
      return persist();
    }
    return _receiptSave ??= Future<void>.delayed(
      const Duration(milliseconds: 60),
      () {
        // persist() snapshots synchronously. Changes arriving during disk
        // IO must join a new save, never the already frozen transaction.
        _receiptSave = null;
        return persist();
      },
    );
  }

  // Only incoming chat attachments can share these commits. The first
  // snapshot is immediate. Any changes made while it is being saved wait
  // for a fresh snapshot together; they cannot join the frozen first one.
  // Keep unrelated configuration writes and rollback journals independent.
  Future<void> _persistInbox() {
    if (_stopping) return persist();
    final queued = _queuedInboxSave;
    if (queued != null) return queued;

    Future<void> write() {
      _queuedInboxSave = null;
      return _inboxSave = Future<void>.sync(persist).whenComplete(() {
        _inboxSave = null;
      });
    }

    final current = _inboxSave;
    if (current == null) return write();
    // Report failure to that snapshot's callers only. The next group can
    // still commit after a transient storage error.
    return _queuedInboxSave = current
        .catchError((Object _) {})
        .then((_) => write());
  }

  Future<void> _applyReceipt(String peer, Json receipt) async {
    final t = _tasks
        .where(
          (t) =>
              t['outgoing'] == true &&
              t['to'] == peer &&
              t['key'] == receipt['key'],
        )
        .firstOrNull;
    final state = receipt['state'],
        total = receipt['total'],
        done = receipt['done'];
    if (t == null ||
        (!_finalStates.contains(state) &&
            state != 'waiting' &&
            state != 'reconnecting') ||
        total is! int ||
        done is! int ||
        done < 0 ||
        total < done ||
        (t['dir'] != true && total != t['size']) ||
        (state == 'complete' && total != done)) {
      throw const FormatException('回执无效');
    }
    if (!_activeTask(t) ||
        (done < t['done'] &&
            !_finalStates.contains(state) &&
            receipt['checkpoint'] != true)) {
      return;
    }
    final initial = t['accepted'] != true;
    _speed(t, done);
    final offset = receipt['resumedAt'];
    t.addAll({
      'state': state,
      'total': total,
      'updated': now,
      'accepted': state != 'declined',
      if (state == 'error') 'error': '对方未能保存文件，详情请在接收端查看',
      if (state != 'waiting') 'speed': 0,
      if (offset is int && offset > 0 && offset <= total) 'resumedAt': offset,
    });
    if (!_activeTask(t)) {
      _samples.remove(t['key']);
      _retry.remove(t['key']);
      // A large offline queue may receive no new jobs during its entire
      // drain. Exclude completed batches from subsequent settings writes.
      _trim();
    }
    if (initial || !_activeTask(t)) {
      _inboxRetry.remove(peer);
      _offerSlots.remove(peer)?.complete();
      _syncFileMessage(t);
      await _persistReceipt(t);
      if (t['sharedRef'] != null && !_activeTask(t)) await _collectShares();
    } else {
      _saveSoon();
    }
  }

  String _enqueue(String peer, String op, Json data) {
    final key = "$op/$peer/${data['key']}";
    _outbox[key] = {'peer': peer, 'op': op, 'data': data};
    _watchTransfers();
    return key;
  }

  Future<void> _durable(String key, {bool inbox = false}) async {
    final item = _outbox[key]!;
    _committing.add(item);
    try {
      item.remove('retrySave');
      await (inbox ? _persistInbox() : persist());
    } catch (_) {
      // A periodic or in-flight delivery must not send the terminal
      // acknowledgement after its settings write failed.
      if (inbox) item['retrySave'] = true;
      rethrow;
    } finally {
      _committing.remove(item);
    }
    unawaited(_deliver(key));
  }

  Future<void> _receipt(
    Json offer,
    String state, {
    Json? task,
    bool checkpoint = false,
  }) async {
    final token = offer['receipt'];
    if (token == null) return;
    final key = _enqueue(offer['from'], 'receipt', {
      'key': token,
      if (checkpoint) 'checkpoint': true,
      'state': state,
      'done': task?['done'] ?? 0,
      'total': offer['dir'] == true ? (task?['total'] ?? 0) : offer['size'],
      'resumedAt': ?task?['resumedAt'],
    });
    if (_finalStates.contains(state)) {
      return _durable(key, inbox: task?['chat'] == true);
    }
    await _deliver(key);
  }

  Future<void> _deliver(String key) async {
    final item = _outbox[key];
    if (item == null ||
        _committing.contains(item) ||
        !active ||
        _stopping ||
        _notifying.contains(key)) {
      return;
    }
    if (item['retrySave'] == true) {
      await _durable(key, inbox: true).catchError((Object _) {});
      return;
    }
    _notifying.add(key);
    try {
      await remote(item['peer'], item['op'], item['data']);
      if (identical(_outbox[key], item)) {
        _outbox.remove(key);
        _saveSoon();
      }
    } catch (e) {
      if (!_temporary(e) && identical(_outbox[key], item)) {
        _outbox.remove(key);
        _saveSoon();
      }
    } finally {
      _notifying.remove(key);
      if (_outbox.containsKey(key) && !identical(_outbox[key], item)) {
        unawaited(_deliver(key));
      }
    }
  }

  Future<void> _withdraw(String peer, dynamic token) async {
    if (!validId(token)) throw const FormatException('邀请无效');
    _withdrawn['$peer/$token'] = now;
    while (_withdrawn.length > 1024) {
      _withdrawn.remove(_withdrawn.keys.first);
    }
    _offers.removeWhere((o) {
      if (o['from'] != peer || o['receipt'] != token) return false;
      _markOffer(o, 'cancelled');
      return true;
    });
    for (final t in _tasks.toList()) {
      if (t['from'] == peer && t['receipt'] == token) await _cancel(t);
    }
    await persist();
  }

  Future<void> _forgetTransfers(String peer) async {
    _inboxRetry.remove(peer);
    _offers.removeWhere((o) => o['from'] == peer);
    for (final t in _tasks.where(_activeTask).toList()) {
      if (t['from'] == peer || t['to'] == peer) await _cancel(t);
    }
    _outbox.removeWhere((_, e) => e['peer'] == peer);
  }

  Future<void> _cancel(Json t) async {
    if (!_activeTask(t)) return;
    t.addAll({'state': 'cancelled', 'speed': 0});
    _syncFileMessage(t);
    _samples.remove(t['key']);
    _retry.remove(t['key']);
    if (t['outgoing'] == true) {
      final key = _enqueue(t['to'], 'withdraw', {'key': t['key']});
      await _durable(key);
      if (t['sharedRef'] != null) await _collectShares();
    } else {
      await _settle(t);
    }
  }

  Future<void> _settle(Json t) async {
    final String key = t['key'];
    if (t['external'] == true) _dropOrigins.remove(key);
    _samples.remove(key);
    _retry.remove(key);
    t['speed'] = 0;
    _syncFileMessage(t);
    _trim();
    final String? release = t['to'] == id
        ? null
        : _enqueue(t['to'], 'resume', {'action': 'release', 'key': key});
    // Publish the terminal state and its receipt before releasing completion
    // markers. A restart between commit and acknowledgement is then idempotent.
    if (release != null) {
      await _durable(release);
      return;
    }
    if (t['receipt'] != null) {
      await _receipt(t, t['state'], task: t);
    } else {
      await persist();
    }
    await _storageFor(t).cancelResume(t['from'], key);
  }

  Future<Json> _startTransfer(
    String source,
    Json item,
    String dest,
    String folder, {
    Json? offer,
  }) async {
    final t = <String, dynamic>{
      'key': randomKey(),
      'from': source,
      'to': dest,
      if (offer?['chat'] != true) ...{
        'fromShare': ?_scope(source),
        'toShare': ?_scope(dest),
      },
      'folder': folder,
      ...normalize(item),
      'done': 0,
      'total': item['dir'] == true ? 0 : item['size'],
      'state': 'running',
      'at': now,
      'receipt': ?offer?['receipt'],
      if (offer?['chat'] == true) 'chat': true,
    };
    _track(t);
    _syncFileMessage(t);
    try {
      if (folder.isNotEmpty) {
        for (final part in folder.split('/')) {
          checkedName(part);
        }
      }
      if (source == dest) {
        final windows =
            (source == id ? platform : peers[source]?['platform']) == 'Windows';
        String canonical(String value) => windows ? value.toLowerCase() : value;
        final path = canonical(t['path']);
        final target = canonical(joinPath(folder, t['name']));
        if (target == path || (t['dir'] && target.startsWith('$path/'))) {
          throw const FormatException('无法复制到自身目录');
        }
      }
      await (t['chat'] == true ? _persistInbox() : persist());
      if (_activeTask(t)) _launch(t);
    } catch (e) {
      t.addAll({'state': 'error', 'error': message(e)});
      await _settle(t);
    }
    return t;
  }

  void _launch(Json t) {
    final String key = t['key'];
    if (_stopping || _workers.containsKey(key)) return;
    // Reconnecting a large inbox and dragging a directory share the same
    // disk, network sockets and hash isolates. Bound all copy workers.
    if (_runningCopies >= 3) {
      t['state'] = 'waiting';
      if (t['receipt'] != null) {
        unawaited(_receipt(t, 'waiting', task: t));
      }
      return;
    }
    _runningCopies++;
    _retry.remove(key);
    t['state'] = 'running';
    _watchTransfers();
    _workers[key] = _duringTransfer(() => _transfer(t))
        .catchError((Object e) {
          if (_activeTask(t)) t.addAll({'state': 'error', 'error': message(e)});
          if (t['external'] == true) _dropOrigins.remove(key);
          _saveSoon();
        })
        .whenComplete(() {
          _workers.remove(key);
          _runningCopies--;
          if (!_stopping && active) {
            final next = _tasks.reversed
                .where((task) => task['outgoing'] != true && _readyCopy(task))
                .firstOrNull;
            if (next != null) _launch(next);
          }
        });
  }

  Future<void> _transfer(Json t) async {
    final String from = t['from'], to = t['to'], key = t['key'];
    final generation = _generation;
    bool connectionChanged() => generation != _generation && !_localCopy(t);
    var notified = 0;
    void guard() {
      if (t['state'] == 'cancelled') throw const FormatException('已取消');
      if (_stopping || t['state'] != 'running' || connectionChanged()) {
        throw const SocketException('连接已更改');
      }
      if (t['receipt'] != null && now - notified >= 750) {
        notified = now;
        unawaited(_receipt(t, 'waiting', task: t));
      }
    }

    final todo = <(Json, String)>[];
    final staged = t['replace'] != null;
    DropSource? external;
    int total = 0;
    Future<void> collect(Json item, String folder, int depth) async {
      guard();
      if (depth > 60 || todo.length >= 20000) {
        throw const FormatException('目录层级或文件数量超出限制');
      }
      final path = joinPath(folder, depth == 0 ? t['name'] : item['name']);
      todo.add((item, path));
      if (item['dir']) {
        final children =
            await (external?.list(item['path']) ??
                entries(
                  from,
                  item['path'],
                  strict: true,
                  scope: t['fromShare'],
                ));
        children.sort((a, b) => (a['path'] as String).compareTo(b['path']));
        for (final child in children) {
          if (joinPath(item['path'], child['name']) != child['path']) {
            throw const FormatException('目录无效');
          }
          await collect(child, path, depth + 1);
        }
      } else {
        total += item['size'] as int;
      }
    }

    try {
      if (from == id) _checkScope(t['fromShare']);
      if (to == id) _checkScope(t['toShare']);
      external = _dropSource(t);
      await collect(normalize(t), staged ? '' : t['folder'], 0);
      guard();
      if (t['dir']) {
        final manifest = sha256
            .convert(
              utf8.encode(jsonEncode([for (final pair in todo) pair.$1])),
            )
            .toString();
        if (t['manifest'] != null && t['manifest'] != manifest) {
          throw const FormatException('源目录内容已变更，请重新选择');
        }
        if (t['manifest'] == null) {
          t['manifest'] = manifest;
          await persist();
        }
      }
      t['total'] = total;
      var base = 0;
      for (final (item, path) in todo) {
        if (t['staged'] == true) break;
        guard();
        if (item['dir']) {
          if (to == id) {
            await share.resumeDirectory(path, from, key, staged: staged);
          } else {
            final ack = await remote(to, 'resume', {
              'key': key,
              'shareId': ?t['toShare'],
              'action': staged ? 'stageDirectory' : 'mkdir',
              'path': path,
            });
            if (ack['busy'] == true) throw const HttpException('接收端正在保存进度');
          }
          continue;
        }
        await _copyFile(t, item, path, base, guard, external: external);
        base += item['size'] as int;
        _speed(t, base);
      }
      guard();
      if (staged) {
        // Journal the hand-off before the no-replace rename. If the response
        // is lost, retry the same commit without uploading a second tree.
        if (t['staged'] != true) {
          t['staged'] = true;
          await persist();
          guard();
        }
        final target = joinPath(t['folder'], t['name']);
        if (to == id) {
          await share.commitReplacement(target, from, key, t['replace']);
          _clearLocation(target);
        } else {
          final response = await remote(to, 'resume', {
            'action': 'replace',
            'key': key,
            'shareId': ?t['toShare'],
            'path': target,
            'existing': t['replace'],
          });
          if (response['busy'] == true) throw const ResumeBusy();
          if (response['complete'] != true) {
            throw const FormatException('目标设备没有确认替换');
          }
        }
        guard();
      }
      if (to == id && from != id && t['chat'] != true) {
        // Keep the root of a large download after its individual children
        // have filled the bounded cache. Refresh existing insertion order.
        for (final (item, path) in todo.reversed) {
          final record = "$from/${item['path']}";
          saved.remove(record);
          saved[record] = {
            'shareId': ?t['fromShare'],
            'path': staged && (t['folder'] as String).isNotEmpty
                ? "${t['folder']}/$path"
                : path,
            'time': item['time'],
            'size': item['size'],
            'stamp': ?item['stamp'],
            'dir': item['dir'],
          };
        }
        while (saved.length > 2000) {
          saved.remove(saved.keys.first);
        }
      }
      t['state'] = 'complete';
    } catch (e) {
      if (!_activeTask(t)) {
        if (to == id && t['state'] == 'cancelled') {
          await _storageFor(t).cancelResume(from, key);
        }
        return;
      }
      if (_temporary(e) || connectionChanged()) {
        _disconnected(t);
        if (_stopping) return;
        for (final peer in {from, to}..remove(id)) {
          if (active && server != null) unawaited(check(peer));
        }
        if (t['receipt'] != null) {
          unawaited(_receipt(t, 'reconnecting', task: t));
        }
        _saveSoon();
        return;
      }
      t.addAll({'state': 'error', 'error': message(e)});
    }
    await _settle(t);
  }
}
