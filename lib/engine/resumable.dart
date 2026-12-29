part of 'desk.dart';

// Wire operations use the paired identity, never an owner supplied in a body.
// Keep remote writes disjoint from a user's own pulls from the same peer.
String _writerId(String peer) => fingerprint(utf8.encode('upload:$peer'));

extension _Resumable on Desk {
  Future<String> _version(Json item, {File? attachment}) async {
    final file = attachment ?? File(await share.resolve(item['path']));
    Future<void> verify() async {
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file ||
          stat.size != item['size'] ||
          stat.modified.millisecondsSinceEpoch != item['time']) {
        throw const FormatException('源文件已更改，请重新选择');
      }
    }

    await verify();
    // Share only in-flight work across recipients. Reopening a completed hash
    // from a cache keyed only by name, size and mtime could miss an edit.
    final label = jsonEncode([file.path, item['size'], item['time']]);
    final work = _hashes.putIfAbsent(
      label,
      () => fileSha256(file.path, sizeHint: item['size']),
    );
    try {
      final digest = await work;
      await verify();
      return digest;
    } finally {
      if (identical(_hashes[label], work)) _hashes.remove(label);
    }
  }

  Future<void> _serveResume(HttpRequest q, String peer, bool writable) async {
    final r = q.response;
    if (q.uri.path == '/version' && q.method == 'POST') {
      final data = await body(q);
      _checkScope(data['shareId']);
      final item = normalize(data);
      final file = data['chat'] == null
          ? await _offeredFile(peer, item['path'])
          : await _attachment(peer, data['chat'], item['path']);
      reply(r, {'digest': await _version(item, attachment: file)});
      return;
    }
    final owner = _writerId(peer);
    void checkOpen(String key) {
      if (_releasedUploads.contains((owner, key))) {
        throw const FormatException('传输已结束');
      }
    }

    try {
      if (q.uri.path == '/resume' && q.method == 'POST') {
        final a = await body(q);
        final key = a['key'];
        if (!validId(key)) throw const FormatException('无效的续传编号');
        if (a['action'] == 'release') {
          // Control requests and payloads can take different routes. A late
          // upload must not recreate a tree already discarded on cancel.
          _releasedUploads.add((owner, key as String));
          if (_releasedUploads.length > 4096) {
            _releasedUploads.remove(_releasedUploads.first);
          }
          await share.cancelResume(owner, key);
          reply(r, {});
          return;
        }
        if (!writable) throw const FormatException('对方未开启远程写入');
        checkOpen(key);
        _checkScope(a['shareId']);
        if (a['action'] == 'replace') {
          final String path = a['path'];
          if (_usesTarget(id, path)) throw const ResumeBusy();
          await _duringTransfer(() async {
            await share.commitReplacement(path, owner, key, a['existing']);
            _clearLocation(path);
            await persist();
          });
          reply(r, {'complete': true});
          return;
        }
        if (a['action'] == 'mkdir' || a['action'] == 'stageDirectory') {
          await share.resumeDirectory(
            a['path'],
            owner,
            key,
            staged: a['action'] == 'stageDirectory',
          );
          reply(r, {});
          return;
        }
        if ((a['action'] == 'status' || a['action'] == 'stageStatus') &&
            validId(a['digest'])) {
          final item = normalize(a);
          final status = await share.resumeStatus(
            item['path'],
            owner,
            key,
            item['size'],
            item['time'],
            digest: a['digest'],
            staged: a['action'] == 'stageStatus',
          );
          reply(r, {'offset': status.offset, 'complete': status.complete});
          return;
        }
      }
      if (q.uri.path == '/upload' && q.method == 'PUT' && writable) {
        _checkScope(q.headers.value('x-sync-share'));
        String header(String key) => q.headers.value('x-sync-$key') ?? '';
        final key = header('transfer'), digest = header('digest');
        checkOpen(key);
        final size = int.tryParse(header('size')),
            time = int.tryParse(header('time')),
            offset = int.tryParse(header('offset'));
        if (!validId(key) ||
            !validId(digest) ||
            size == null ||
            time == null ||
            offset == null ||
            offset < 0 ||
            size < offset ||
            q.contentLength != size - offset) {
          throw const FormatException('续传参数无效');
        }
        await _duringTransfer(
          () => share.writeResumable(
            q.uri.queryParameters['path'] ?? '',
            owner,
            key,
            size,
            time,
            offset,
            q.timeout(const Duration(seconds: 35)),
            digest: digest,
            staged: header('stage') == '1',
          ),
        );
        reply(r, {'offset': size, 'complete': true});
        return;
      }
      throw const FormatException('对方未开启远程写入或不支持续传');
    } on ResumeBusy {
      reply(r, {'busy': true});
    }
  }

  Future<void> _copyFile(
    Json task,
    Json item,
    String path,
    int base,
    void Function() guard, {
    DropSource? external,
    Share? output,
  }) async {
    final String from = task['from'], to = task['to'], key = task['key'];
    final int size = item['size'], time = item['time'];
    final storage = output ?? _storageFor(task);
    final staged = task['replace'] != null;
    final String? chat = task['chat'] == true ? task['receipt'] : null;
    if (chat != null) {
      await _fileDirectory(from, chat);
      path = '$from/$chat/$path';
    }
    final digest = from == id
        ? await _version(
            item,
            attachment: external == null
                ? null
                : File(await external.resolve(item['path'])),
          )
        : (await remote(from, 'version', {
            ...normalize(item),
            'shareId': ?task['fromShare'],
            'chat': ?chat,
          }))['digest'];
    if (!validId(digest)) throw const FormatException('对方未返回有效的文件摘要');
    guard();
    if (task['dir'] != true) {
      if (task['digest'] != null && task['digest'] != digest) {
        throw const FormatException('源文件已更改，请重新选择');
      }
      if (task['digest'] == null) {
        task['digest'] = digest;
        if (output == null) {
          await (chat != null ? _persistInbox() : persist());
        }
        guard();
      }
    }
    Future<Stream<List<int>>> openRange(int offset) async {
      guard();
      if (offset > 0 || task['done'] > base) {
        task['resumedAt'] = base + offset;
        // Report an actual, validated offset, not the amount buffered in a socket.
        _speed(task, base + offset);
        if (task['receipt'] != null) {
          unawaited(_receipt(task, 'waiting', task: task, checkpoint: true));
        }
      }
      _speed(task, base + offset);
      final Stream<List<int>> input;
      if (offset == size) {
        input = const Stream.empty();
      } else if (from == id) {
        input = File(
          await (external ?? share).resolve(item['path']),
        ).openRead(offset, size);
      } else {
        final res = await request(
          from,
          'file',
          path: item['path'],
          range: 'bytes=$offset-',
          headers: {
            'x-sync-time': '$time',
            'x-sync-chat': ?chat,
            'x-sync-share': ?task['fromShare'],
          },
        );
        if (res.statusCode != 206 ||
            res.contentLength != size - offset ||
            res.headers.value('content-range') !=
                'bytes $offset-${size - 1}/$size' ||
            res.headers.value('x-sync-time') != '$time') {
          await res.listen((_) {}).cancel();
          throw const FormatException('源文件已变更或对方未正确响应范围请求');
        }
        input = res;
      }
      try {
        guard();
      } catch (_) {
        await input.listen((_) {}).cancel();
        rethrow;
      }
      var position = offset;
      return input.timeout(const Duration(seconds: 35)).map((chunk) {
        guard();
        position += chunk.length;
        if (to != id) _speed(task, base + position);
        return chunk;
      });
    }

    if (to == id) {
      final previous = await storage.receiveResumable(
        path,
        from,
        key,
        size,
        time,
        openRange,
        digest: digest,
        staged: staged,
        progress: (written) {
          guard();
          _speed(task, base + written);
        },
      );
      if (previous.complete) {
        guard();
        _samples.remove(key);
      }
      return;
    }

    final status = await remote(to, 'resume', {
      'action': staged ? 'stageStatus' : 'status',
      'shareId': ?task['toShare'],
      'key': key,
      'path': path,
      'size': size,
      'time': time,
      'digest': digest,
    });
    if (status['busy'] == true) throw const HttpException('接收端正在保存进度');
    final int offset = status['offset'];
    final bool complete = status['complete'];
    guard();
    if (offset < 0 || offset > size || (complete && offset != size)) {
      throw const FormatException('接收端返回的文件位置无效');
    }
    if (complete) {
      _samples.remove(key);
      return;
    }
    final stream = await openRange(offset);
    final ack = await body(
      await request(
        to,
        'upload',
        path: path,
        stream: stream,
        length: size - offset,
        headers: {
          'x-sync-transfer': key,
          if (staged) 'x-sync-stage': '1',
          'x-sync-share': ?task['toShare'],
          'x-sync-offset': '$offset',
          'x-sync-size': '$size',
          'x-sync-time': '$time',
          'x-sync-digest': digest,
        },
      ),
    );
    if (ack['busy'] == true) throw const HttpException('接收端正在保存进度');
    if (ack['complete'] != true || ack['offset'] != size) {
      throw const FormatException('对方未确认完整接收文件');
    }
  }
}
