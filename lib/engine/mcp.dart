part of 'desk.dart';

// Deliberately separate from Desk.call, the peer protocol and HTTP handlers.
// Every public response is projected onto a small set of allowed fields.
extension DeskMcp on Desk {
  Future<Json> mcpCall(String name, Json args) =>
      _usingContent(() => _mcpCall(name, args));

  Future<Json> _mcpCall(String name, Json args) async {
    if (_stopping) throw const FormatException('客户端已关闭');
    final fields = switch (name) {
      'syncdesk_get_status' ||
      'syncdesk_list_devices' ||
      'syncdesk_list_chats' => const <String>{},
      'syncdesk_read_messages' => const {'device', 'limit', 'before'},
      'syncdesk_list_transfers' => const {'device', 'limit'},
      'syncdesk_send_text' => const {'devices', 'text'},
      'syncdesk_send_files' => const {'devices', 'paths'},
      _ => throw const FormatException('不支持的工具'),
    };
    if (args.keys.any((key) => !fields.contains(key))) {
      throw const FormatException('存在不支持的参数');
    }
    switch (name) {
      case 'syncdesk_get_status':
        return {
          'name': this.name,
          'platform': platform,
          'onlineCount': trusted.keys.where(_mcpOnline).length,
          'network': !active
              ? 'paused'
              : server == null || addresses.isEmpty
              ? 'offline'
              : 'online',
        };
      case 'syncdesk_list_devices':
        return {
          'devices': [for (final key in _mcpKeys) _mcpDevice(key)],
        };
      case 'syncdesk_list_chats':
        final latest = {
          for (final row in _presentPage(_store.summaries())) row['peer']: row,
        };
        return {
          'chats': [
            for (final key in _mcpKeys)
              {
                ..._mcpDevice(key),
                'device': _mcpAlias(key),
                'unread': latest[key]?['unread'] ?? 0,
                'latest': latest[key] == null
                    ? null
                    : _mcpMessage(latest[key]!, summary: true),
              },
          ],
        };
      case 'syncdesk_read_messages':
        final key = _mcpPeer(args['device']);
        final limit = _mcpLimit(args, 50);
        final before = args['before'];
        if (args.containsKey('before') &&
            (!validId(before) || _store.get(before, key) == null)) {
          throw const FormatException('无效的分页游标');
        }
        // chatList marks a conversation read. Background tools must not.
        final rows = _store.list(key, before: before, limit: limit + 1);
        final more = rows.length > limit;
        final page = rows.skip(more ? 1 : 0);
        return {
          'device': _mcpAlias(key),
          'messages': [for (final row in _presentPage(page)) _mcpMessage(row)],
          'hasMore': more,
          'nextBefore': more ? page.first['id'] : null,
        };
      case 'syncdesk_list_transfers':
        final key = args.containsKey('device')
            ? _mcpPeer(args['device'])
            : null;
        final limit = _mcpLimit(args, 100);
        final transfers = <Json>[];
        for (final task in _tasks) {
          if (task['chat'] != true) continue;
          final outgoing = task['outgoing'] == true;
          final peer = outgoing ? task['to'] : task['from'];
          if (!_canChatWith(peer) || key != null && key != peer) continue;
          transfers.add({
            'id': outgoing ? task['key'] : task['receipt'],
            'device': _mcpAlias(peer),
            'outgoing': outgoing,
            'name': task['name'],
            'size': task['size'],
            'state': _fileState(task),
            'done': task['done'] ?? 0,
            'total': task['total'] ?? task['size'],
            'speed': task['speed'] ?? 0,
          });
          if (transfers.length == limit) break;
        }
        return {'transfers': transfers};
      case 'syncdesk_send_text':
      case 'syncdesk_send_files':
        final devices = args['devices'];
        if (devices is! List || devices.isEmpty || devices.length > 20) {
          throw const FormatException('每次请选择 1 到 20 台设备');
        }
        final keys = devices.map(_mcpPeer).toSet();
        if (_chats == null) throw const FormatException('本机聊天存储不可用');
        if (name == 'syncdesk_send_text') {
          return _mcpSend(keys, text: _text(args['text']));
        }
        final files = await _mcpFiles(args['paths']);
        if (_stopping || !keys.every(_canChatWith)) {
          throw const FormatException('配对已变化，请重新选择设备');
        }
        return _mcpSend(keys, files: files);
      default:
        throw const FormatException('不支持的工具');
    }
  }

  Iterable<String> get _mcpKeys sync* {
    yield id;
    for (final key in trusted.keys) {
      if (key != id && validId(key)) yield key;
    }
  }

  String _mcpAlias(String key) => key == id ? 'local' : key;
  bool _mcpOnline(String key) =>
      key == id || active && peers[key]?['online'] == true;
  Json _mcpDevice(String key) {
    final peer = trusted[key]?['peer'] ?? peers[key];
    return {
      'id': _mcpAlias(key),
      'name': key == id ? name : cleanName(peer?['name']),
      'platform': key == id ? platform : peer?['platform'],
      'online': _mcpOnline(key),
    };
  }

  String _mcpPeer(Object? value) {
    if (value == 'local') return id;
    if (value is! String || !validId(value) || !_canChatWith(value)) {
      throw const FormatException('请指定本机 local 或已配对设备的完整 ID');
    }
    return value;
  }

  int _mcpLimit(Json args, int maximum) {
    if (!args.containsKey('limit')) return 20;
    final n = args['limit'];
    if (n is! int || n < 1 || n > maximum) {
      throw FormatException('limit 应为 1 到 $maximum 之间的整数');
    }
    return n;
  }

  Json _mcpMessage(Json row, {bool summary = false}) {
    return {
      for (final key in const [
        'id',
        'at',
        'kind',
        'mine',
        'state',
        'read',
        'name',
        'size',
        'done',
        'total',
        'speed',
      ])
        if (row.containsKey(key)) key: row[key],
      if (row['text'] case final String text)
        'text': summary ? String.fromCharCodes(text.runes.take(160)) : text,
    };
  }

  Future<List<(DropSource, Json)>> _mcpFiles(Object? paths) async {
    if (platform != 'Windows' ||
        !Platform.isWindows ||
        paths is! List ||
        paths.isEmpty ||
        paths.length > 40) {
      throw const FormatException('请选择 1 到 40 个 Windows 本地文件');
    }
    final profile = p.dirname(_chatRoot!);
    final privateRoots = [
      if (p.basename(profile).toLowerCase() == 'syncdesk') profile,
      for (final variable in ['APPDATA', 'LOCALAPPDATA'])
        if (Platform.environment[variable] case final String base)
          p.join(base, 'SyncDesk'),
      for (final folder in ['SyncDeskCad', 'SyncDeskPdf'])
        p.join(_viewerCache, folder),
    ];
    final entries = <(DropSource, Json)>[];
    final selected = List<Object?>.from(paths);
    for (final path in selected) {
      if (path is! String ||
          path.length > 4096 ||
          !RegExp(r'^[a-zA-Z]:\\').hasMatch(path) ||
          path.contains('\x00')) {
        throw const FormatException('请使用 Windows 本地文件绝对路径');
      }
      try {
        final source = DropSource(path);
        _checkDropBoundary(path);
        if (privateRoots.any(
              (root) => p.equals(root, path) || p.isWithin(root, path),
            ) ||
            const {
              'settings.dpapi',
              'settings.enc',
            }.contains(source.name.toLowerCase())) {
          throw const FormatException('不能发送应用私有文件');
        }
        if (entries.any((row) => p.equals(row.$1.source, path))) continue;
        final item = await source.describe();
        if (item['dir'] == true ||
            !p.equals(await File(path).resolveSymbolicLinks(), path)) {
          throw const FormatException('只允许本地常规文件');
        }
        await _folderStore.checkRoot(source.root);
        await _covers.checkRoot(source.root);
        final handle = await File(await source.resolve(source.name)).open();
        await handle.close();
        entries.add((source, item));
      } on FileSystemException {
        throw const FormatException('文件不可读取，请检查选择的文件');
      }
    }
    return entries;
  }

  Future<Json> _mcpSend(
    Set<String> keys, {
    String? text,
    List<(DropSource, Json)> files = const [],
  }) async {
    final results = <Json>[];
    final batch = randomKey();
    Future<void> submit(String key, (DropSource, Json)? file) async {
      final result = <String, dynamic>{
        'device': _mcpAlias(key),
        if (file != null) 'name': file.$2['name'],
      };
      try {
        if (_stopping || !_canChatWith(key)) {
          throw const FormatException('会话不可用');
        }
        final String token = file == null
            ? (await _chatRpc('chatSend', key, {'text': text}))['id']
            : await _sendAttachment(key, batch, file.$2, dropped: file.$1);
        result['id'] = token;
        result['state'] = _presentPage([
          _store.get(token, key)!,
        ]).single['state'];
        result['queued'] = !_mcpOnline(key);
      } catch (error) {
        result.addAll({'state': 'error', 'error': message(error)});
      }
      results.add(result);
    }

    if (text != null) {
      for (final key in keys) {
        await submit(key, null);
      }
    } else {
      await _duringTransfer(() async {
        for (final key in keys) {
          for (final file in files) {
            await submit(key, file);
          }
        }
      });
    }
    return {
      'count': results.where((row) => row['state'] != 'error').length,
      'results': results,
    };
  }
}
