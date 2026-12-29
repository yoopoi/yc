part of 'desk.dart';

extension _MessageRemoval on Desk {
  Future<void> _retireChatTasks(String peer, [Set<String>? messages]) async {
    bool matches(Json task) {
      if (task['chat'] != true) return false;
      final outgoing = task['outgoing'] == true;
      return (outgoing ? task['to'] : task['from']) == peer &&
          (messages == null ||
              messages.contains(outgoing ? task['key'] : task['receipt']));
    }

    final related = _tasks.where(matches).toList();
    for (final task in related) {
      if (_activeTask(task)) await _cancel(task);
    }
    // Wait for cancelled imports to stop before removing their private files.
    for (final task in related) {
      final worker = _workers[task['key']];
      if (worker != null) await worker.catchError((Object _) {});
    }
    _tasks.removeWhere(matches);
  }

  Set<String> _messageIds(String peer, Json args, {bool singleAllowed = true}) {
    if (!validId(peer) ||
        args.containsKey('id') == args.containsKey('ids') ||
        (!singleAllowed && args.containsKey('id'))) {
      throw const FormatException('请选择会话和消息');
    }
    final raw = args.containsKey('id') ? [args['id']] : args['ids'];
    if (raw is! List || raw.isEmpty || !raw.every(validId)) {
      throw const FormatException('消息无效');
    }
    final ids = raw.cast<String>().toSet();
    if (ids.length > 100) throw const FormatException('一次最多选择 100 条消息');
    return ids;
  }

  Future<Json> _dragChatOut(String peer, Json args) async {
    if (!_chatActions.contains(ChatFileAction.dragOut) ||
        !_canChatWith(peer) ||
        args['device'] != peer ||
        args.keys.any((k) => k != 'device' && k != 'ids')) {
      throw const FormatException('此设备或会话不支持拖出附件');
    }
    final ids = _messageIds(peer, args, singleAllowed: false);
    // Only paths resolved from local SQLite rows can reach OLE. A failed
    // lookup aborts the entire drag, so the drag count never overpromises.
    final files = await Future.wait(
      ids.map((key) => _chatPreviewFile(peer, key)),
    );
    if (!_canChatWith(peer)) throw const FormatException('设备已取消配对');
    final dropped = await native('dragChatFiles', {
      'paths': files.map((file) => file.path).toSet().toList(),
    });
    return {'dropped': dropped == true};
  }

  Future<Json> _deleteMessages(String peer, Json args) async {
    final ids = _messageIds(peer, args);
    _finishChatImport();
    final files = <String>{};
    final received = <String>{};
    // Validate the entire selection before stopping any transfers.
    for (final token in ids) {
      final row = _store.get(token, peer);
      if (row == null) throw const FormatException('消息已删除，请重新选择');
      if (row['kind'] != 'file') continue;
      files.add(token);
      if (row['mine'] != true) received.add(token);
    }
    if (files.isNotEmpty) {
      _chatLinks.removeWhere(
        (_, entry) => entry.$1 == peer && files.contains(entry.$2),
      );
      final incoming = _offers
          .where(
            (o) =>
                o['chat'] == true &&
                o['from'] == peer &&
                files.contains(o['receipt']),
          )
          .toList();
      for (final offer in incoming) {
        _offers.remove(offer);
        await _receipt(offer, 'declined');
      }
      await _retireChatTasks(peer, files);
      for (final token in received) {
        _withdrawn['$peer/$token'] = now;
      }
      while (_withdrawn.length > 1024) {
        _withdrawn.remove(_withdrawn.keys.first);
      }
      await persist();
    }
    await _store.eraseMessages(peer, id, ids.toList());
    for (final token in files) {
      _covers.discard(_chatCoverKey(peer, token));
    }
    // Deleting a predecessor may unblock a later queued text.
    _flushTexts(peer);
    return {'count': ids.length};
  }
}
