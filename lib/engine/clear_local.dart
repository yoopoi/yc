part of 'desk.dart';

extension _LocalContent on Desk {
  Future<T> _usingContent<T>(Future<T> Function() use) async {
    if (_maintenance != null) throw const FormatException('正在整理本机数据，请稍后再试');
    _contentUsers++;
    try {
      return await use();
    } finally {
      _contentUsers--;
    }
  }

  // Stop network admission, not the user's foreground lifecycle. In
  // particular, a phone hidden by a picker must not be brought online here.
  Future<Json> _contentMaintenance(Future<Json> Function() run) async {
    if (_stopping || _maintenance != null || _networkChanges != 0) {
      throw const FormatException('正在整理本机数据或切换网络，请稍后再试');
    }
    if (_chats == null) throw const FormatException('本机聊天存储不可用');
    if (_contentUsers != 0 ||
        busyTransferring ||
        _workers.isNotEmpty ||
        _sendingText.isNotEmpty ||
        _resending.isNotEmpty ||
        _committing.isNotEmpty ||
        _processingShares ||
        _draftBusy.isNotEmpty ||
        _draftPublishing != null ||
        _exports.isNotEmpty ||
        _viewerSession != null ||
        _syncJobs.values.any((job) => job.running != null)) {
      throw const FormatException('文件正在使用或传输中，请稍后再试');
    }
    final gate = _maintenance = Completer<void>();
    _networkChanges++;
    try {
      await _applyActivity();
      await _receiptSave;
      await (_queuedInboxSave ?? _inboxSave);
      await _reclaimShares;
      _finishChatImport();
      return await run();
    } finally {
      _networkChanges--;
      try {
        await _applyActivity();
      } finally {
        _maintenance = null;
        gate.complete();
      }
    }
  }

  Future<Json> _clearLocalContent() async {
    // Bulk deletion can reopen the database on a worker. Refuse a missing
    // or replaced volume before touching either the queue or the store.
    await _checkStoredContent(_contentPaths, settings['contentLocation']);
    // A local erase is not a remote withdrawal or a contact removal. Remove
    // the persisted replay sources before deleting any chat rows or files.
    final tasks = _tasks.toList();
    final offers = _offers.toList();
    final previousOutbox = Map.of(_outbox);
    final withdrawn = Map.of(_withdrawn);
    final oldRecent = recent.toList();
    final oldSaved = Map.of(saved);
    final unclaimed = _sharedInbox == null ? <Json>[] : await _pendingShares();
    final jobs = tasks.where((t) => t['chat'] == true).toList();
    void retire(Json item) {
      final peer = item['from'], token = item['receipt'];
      if (!validId(peer) || !validId(token)) return;
      _withdrawn['$peer/$token'] = now;
      while (_withdrawn.length > 1024) {
        _withdrawn.remove(_withdrawn.keys.first);
      }
      _outbox.remove('receipt/$peer/$token');
    }

    for (final task in jobs) {
      if (task['outgoing'] == true) {
        _outbox.remove("withdraw/${task['to']}/${task['key']}");
      } else {
        retire(task);
      }
    }
    for (final offer in offers.where((o) => o['chat'] == true)) {
      retire(offer);
    }
    _tasks.removeWhere((t) => t['chat'] == true);
    _offers.removeWhere((o) => o['chat'] == true);
    recent.clear();
    saved.clear();
    for (final item in unclaimed) {
      _claimedShares[item['path']] = item['name'];
    }
    try {
      await persist();
    } catch (_) {
      _tasks
        ..clear()
        ..addAll(tasks);
      _offers
        ..clear()
        ..addAll(offers);
      _outbox
        ..clear()
        ..addAll(previousOutbox);
      _withdrawn
        ..clear()
        ..addAll(withdrawn);
      recent.addAll(oldRecent);
      saved.addAll(oldSaved);
      for (final item in unclaimed) {
        _claimedShares.remove(item['path']);
      }
      rethrow;
    }

    final count = await _store.eraseAll(id);
    _drafts.clear();
    _chatLinks.clear();
    _links.clear();
    _clip = null;
    _directories.clear();
    for (final task in jobs) {
      _retry.remove(task['key']);
      _samples.remove(task['key']);
      if (task['outgoing'] != true && _activeTask(task)) {
        await _chatFiles.cancelResume(task['from'], task['key']);
      }
    }
    await _recoverDrafts();
    await _collectShares();
    _covers.clear();
    var cleanupPending =
        _store.pendingAttachmentCleanup ||
        unclaimed.any((item) => _claimedShares.containsKey(item['path']));
    if (!testing) {
      if (platform == 'Android') {
        try {
          if (await native('clearChatExports', {}) != true) {
            cleanupPending = true;
          }
        } on Object {
          cleanupPending = true;
        }
      }
      for (final kind in ['Pdf', 'Cad']) {
        await _clearAbandoned(Directory(p.join(_viewerCache, 'SyncDesk$kind')));
      }
    }
    return {'count': count, if (cleanupPending) 'pendingCleanup': true};
  }
}
