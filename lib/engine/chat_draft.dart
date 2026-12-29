part of 'desk.dart';

const _maxDraftFiles = 40;
const _draftPrefix = 'd4af7001';

class _DraftFile {
  _DraftFile(this.peer, this.item);

  final String peer;
  final Json item;
  final String token = randomKey();
  final String ticket = randomKey();
  String get name => item['name'];
  String? get kind =>
      name.toLowerCase().endsWith('.ts') ? null : thumbnailKind(name);
  Uint8List? thumbnail;
  int? duration;

  Json get display => {
    'token': token,
    'name': name,
    'size': item['size'],
    'thumbnail': ?thumbnail,
    'durationMs': ?duration,
  };
}

extension _ChatDraft on Desk {
  Iterable<_DraftFile> _draftsFor(String peer) =>
      _drafts.values.where((d) => d.peer == peer);

  _DraftFile _draft(String peer, dynamic token) {
    final file = _drafts[token];
    if (file == null || file.peer != peer) {
      throw const FormatException('附件已失效，请重新选择');
    }
    return file;
  }

  Future<File> _draftCopy(_DraftFile draft) async {
    final file = File(
      await _chatFiles.resolve('${draft.peer}/${draft.token}/${draft.name}'),
    );
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file ||
        stat.size != draft.item['size'] ||
        stat.modified.millisecondsSinceEpoch != draft.item['time']) {
      throw const FormatException('暂存附件已更改，请移除后重新选择');
    }
    return file;
  }

  Future<Json> _chatDraft(String op, Json args) async {
    final peer = args['device'];
    if (_stopping || _chats == null || !validId(peer) || !_canChatWith(peer)) {
      throw const FormatException('请选择本机或已配对的设备');
    }
    if (op == 'chatDraftList') {
      return {
        'items': [for (final file in _draftsFor(peer)) file.display],
      };
    }
    if (op == 'chatDraftPreview') {
      final file = _draft(peer, args['token']);
      if (file.kind != 'image' && file.kind != 'video') {
        throw const FormatException('仅支持预览图片和视频草稿');
      }
      await _draftCopy(file);
      return {
        'url': '$origin/draft/${file.ticket}',
        'name': file.name,
        'size': file.item['size'],
      };
    }
    if (!_draftBusy.add(peer)) throw const FormatException('正在处理附件，请稍后重试');
    try {
      if (op == 'chatDraftAdd') return await _addDraft(peer, args);
      if (op == 'chatDraftRemove') {
        final file = _draft(peer, args['token']);
        await _store.discardDrafts([file.token]);
        _drafts.remove(file.token);
        return {};
      }
      return await _sendDraft(peer, args);
    } finally {
      _draftBusy.remove(peer);
    }
  }

  Future<void> _forgetDrafts([String? peer]) async {
    if (_draftPublishing != null) await _draftPublishing!.future;
    final drafts = peer == null ? _drafts.values : _draftsFor(peer);
    final tokens = [for (final draft in drafts) draft.token];
    for (final token in tokens) {
      _drafts.remove(token);
    }
    if (tokens.isNotEmpty) await _chats?.discardDrafts(tokens);
  }

  // Only clear files from our own per-request picker directories. Copies
  // moved out before a crash are tracked separately by the SQLite journal.
  Future<void> _clearDraftImport(String batch) async {
    if (!validId(batch) || !batch.startsWith(_draftPrefix)) return;
    try {
      final dir = Directory(await _chatFiles.resolve('Import/$batch'));
      await for (final entry in dir.list(followLinks: false)) {
        if (entry is File) await entry.delete();
      }
      await dir.delete();
    } on FileSystemException {
      // A native handle may still be open. Retry on the next launch.
    } on FormatException {
      // Never follow links, even while cleaning up.
    }
  }

  Future<void> _recoverDrafts() async {
    await _store.discardDrafts();
    try {
      final root = Directory(await _chatFiles.resolve('Import'));
      if (await root.exists()) {
        await for (final entry in root.list(followLinks: false)) {
          if (entry is Directory) {
            await _clearDraftImport(p.basename(entry.path));
          }
        }
      }
    } on FileSystemException {
      // Cleanup must not block startup if temporary files are in use.
    } on FormatException {
      // The private import directory has been replaced with a link.
    }
  }

  Future<void> _draftThumbnail(_DraftFile draft) async {
    final kind = draft.kind;
    if (kind != 'image' && kind != 'video') return;
    try {
      await _decodeCover(() async {
        if (_stopping || !_canChatWith(draft.peer)) return;
        final file = await _draftCopy(draft);
        final image = await native('thumbnail', {
          'path': file.path,
          'size': 160,
          if (kind == 'video') 'metadata': true,
        });
        final raw = image is Map ? Json.from(image) : {'data': image};
        final data = _validateThumbnail(raw, kind!)['data'];
        if (data is String) draft.thumbnail = base64Decode(data);
        final ms = raw['durationMs'];
        if (kind == 'video' && ms is int && ms > 0) draft.duration = ms;
      });
    } catch (_) {
      // An unsupported codec should not prevent sending the original file.
    }
  }

  Future<Json> _addDraft(String peer, Json args) async {
    final source = args['source'];
    final action = switch (source) {
      'paste' => 'paste',
      'picker' => 'import',
      'capture' => 'captureChat',
      'bytes' => null,
      _ => throw const FormatException('附件来源无效'),
    };
    final grant = trusted[peer];
    void check() {
      if (_stopping ||
          !identical(grant, trusted[peer]) ||
          !_canChatWith(peer)) {
        throw const FormatException('会话已变更，请重新选择设备');
      }
    }

    // Freeze any Flutter-provided clipboard bytes before yielding. Native file
    // pastes never pass through this bounded image-only conversion.
    Json? image;
    if (source == 'bytes') {
      final bytes = args['bytes'];
      final name = args['name'] ?? '剪贴板图片-$now.png';
      if (bytes is! Uint8List || name is! String) throw _badImage;
      _checkPasteImage(name, bytes);
      image = {'name': name, 'bytes': Uint8List.fromList(bytes)};
    }
    final batch = _draftPrefix + randomKey().substring(_draftPrefix.length);
    await Directory(await _chatFiles.resolve('Import')).create();
    final dir = await Directory(
      await _chatFiles.resolve('Import/$batch'),
    ).create();
    try {
      check();
      if (action != null) {
        final count = await native(action, {'dir': dir.path});
        check();
        if (source == 'paste' && count == 0) {
          final clip = await _chatPasteRead({});
          check();
          if (clip['text'] != null) return clip;
          image = clip;
        }
      }
      final staging = Share(
        Directory(await _chatFiles.resolve('Import/$batch')),
      );
      if (image != null) {
        final Uint8List bytes = image['bytes'];
        await staging.write(image['name'], Stream.value(bytes), bytes.length);
      }
      final items = await staging.listForCopy('');
      if (items.isEmpty) return {'items': <Json>[]};
      if (items.length + _draftsFor(peer).length > _maxDraftFiles) {
        throw const FormatException('一次最多发送 40 个文件');
      }
      if (items.any((item) => item['dir'] == true)) {
        throw const FormatException('请先压缩文件夹再发送');
      }
      final files = [for (final item in items) _DraftFile(peer, item)];
      check();
      _store.reserveDrafts(peer, {
        for (final file in files) file.token: file.name,
      });
      try {
        for (final file in files) {
          check();
          await _fileDirectory(peer, file.token);
          final src = File(await staging.resolve(file.name));
          final dst = File(
            await _chatFiles.resolve('$peer/${file.token}/${file.name}'),
          );
          await movePrivateFile(src, dst);
        }
        await Future.wait(files.map(_draftThumbnail));
        check();
        _drafts.addEntries(files.map((file) => MapEntry(file.token, file)));
        return {
          'items': [for (final file in files) file.display],
        };
      } catch (_) {
        await _chats?.discardDrafts([for (final file in files) file.token]);
        rethrow;
      }
    } finally {
      await _clearDraftImport(batch);
    }
  }

  Future<Json> _sendDraft(String peer, Json args) async {
    final tokens = args['tokens'];
    if (tokens is! List ||
        tokens.length > _maxDraftFiles ||
        !tokens.every(validId) ||
        tokens.toSet().length != tokens.length) {
      throw const FormatException('附件无效或重复，请重新选择');
    }
    final files = [for (final token in tokens) _draft(peer, token)];
    final value = args['text'] ?? '';
    final text = value is String && value.trim().isEmpty ? null : _text(value);
    if (files.isEmpty && text == null) {
      throw const FormatException('请选择附件或输入消息');
    }
    return _publishDraft(peer, files, text);
  }

  Future<Json> _publishDraft(
    String peer,
    List<_DraftFile> files,
    String? text,
  ) async {
    if (_processingShares) throw const FormatException('文件正在处理，请稍后重试');
    _processingShares = true;
    final publishing = _draftPublishing = Completer<void>();
    try {
      _finishChatImport();
      final grant = trusted[peer];
      await Future.wait(files.map(_draftCopy));
      if (_stopping ||
          !_canChatWith(peer) ||
          !identical(grant, trusted[peer])) {
        throw const FormatException('会话已变更，请重新选择设备');
      }
      final rows = <Json>[];
      final jobs = <Json>[];
      final batch = randomKey();
      String? previous;
      // The existing forward dependencies order offers and text even after
      // reconnect, without waiting for a large video to finish downloading.
      for (final file in files) {
        final row = _outgoingFileRow(peer, file.token, file.item);
        if (peer != id) {
          if (previous != null) row['forwardAfter'] = previous;
          final job = _outgoing(peer, file.item, batch);
          job.addAll({
            'chat': true,
            'key': file.token,
            'forwarded': true,
            'forwardAfter': ?previous,
          });
          jobs.add(job);
          previous = file.token;
        }
        rows.add(row);
      }
      if (text != null) {
        rows.add({..._outgoingTextRow(peer, text), 'forwardAfter': ?previous});
      }
      String? warning;
      if (jobs.isEmpty) {
        _store.putBatch(rows);
      } else {
        settings['pendingChatImport'] = rows;
        try {
          await _commitJobs(jobs);
        } catch (_) {
          settings.remove('pendingChatImport');
          rethrow;
        }
        // The queue is durable now. A failed SQLite publication must never
        // ask the user to resend the same batch. Startup replays this journal.
        try {
          _finishChatImport();
        } catch (_) {
          warning = '发送队列已保存，聊天记录将在重启后恢复';
        }
      }
      for (final file in files) {
        _drafts.remove(file.token);
      }
      if (peer != id && warning == null) {
        unawaited(_sendBatch(jobs));
        _flushTexts(peer);
      }
      return {
        'count': rows.length,
        'sent': [for (final file in files) file.token],
        'textSent': text != null,
        'error': ?warning,
      };
    } finally {
      _processingShares = false;
      _draftPublishing = null;
      publishing.complete();
    }
  }
}
