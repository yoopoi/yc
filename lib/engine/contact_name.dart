part of 'desk.dart';

// Queues belong to the running Desk. Only the requested label and sequence
// numbers persist, on the pairing record that authorized this operation.
final _contactJobs = Expando<Map<String, Future<void>>>();
const _contactNameProtocol = 1;

String _contactLabel(Object? input) {
  if (input is! String) throw const FormatException('请输入设备名称');
  if (input.length > 80) throw const FormatException('设备名称不能超过 80 个字符');
  return checkedName(input);
}

extension _ContactName on Desk {
  // Distinct destinations can progress independently. A separate incoming
  // queue serializes edits to this one display name without deadlocking if
  // two contacts edit one another at the same time.
  Future<T> _nameJob<T>(String slot, Future<T> Function() run) {
    final jobs = _contactJobs[this] ??= {};
    final task = (jobs[slot] ?? Future<void>.value()).then((_) => run());
    late final Future<void> tail;
    tail = task.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
      if (identical(jobs[slot], tail)) jobs.remove(slot);
    });
    jobs[slot] = tail;
    return task;
  }

  bool _nameConnected(String key) =>
      active && !_stopping && server != null && peers[key]?['online'] == true;

  bool _supportsNameChange(String key) =>
      peers[key]?['stats']?['contactName'] == _contactNameProtocol;

  Future<Json> _renameContact(String key, Object? value) async {
    final label = _contactLabel(value);
    final grant = trusted[key];
    if (_stopping || key == id || !validId(key) || grant is! Json) {
      throw const FormatException('请选择已配对的其他设备');
    }
    return _nameJob(key, () async {
      if (_stopping || !identical(grant, trusted[key])) {
        throw const FormatException('配对已改变，请重新选择设备');
      }
      if (_nameConnected(key) && !_supportsNameChange(key)) {
        throw const FormatException('请先将对方的硬传更新到支持修改设备名称的版本');
      }
      final previous = grant['pendingName'];
      final revision = grant['nameRevision'] as int? ?? 0;
      grant['pendingName'] = label;
      grant['nameRevision'] = revision + 1;
      try {
        // Save before sending. A restart or a lost acknowledgement can then
        // resend the exact same operation, including its sequence number.
        await persist();
      } catch (_) {
        grant['nameRevision'] = revision;
        if (previous == null) {
          grant.remove('pendingName');
        } else {
          grant['pendingName'] = previous;
        }
        rethrow;
      }
      return {'queued': !await _deliverContactName(key, grant)};
    });
  }

  void _flushContactNames() {
    if (_stopping || !active || server == null) return;
    for (final entry in trusted.entries) {
      final key = entry.key, grant = entry.value;
      if (key == id ||
          grant is! Json ||
          grant['pendingName'] is! String ||
          !_nameConnected(key) ||
          !_supportsNameChange(key) ||
          _contactJobs[this]?.containsKey(key) == true) {
        continue;
      }
      unawaited(
        _nameJob<void>(key, () async {
          try {
            await _deliverContactName(key, grant);
          } on Exception {
            // A failed background attempt leaves the persisted edit intact.
          }
        }),
      );
    }
  }

  Future<bool> _deliverContactName(String key, Json grant) async {
    if (!identical(grant, trusted[key])) {
      throw const FormatException('配对已改变，请重新选择设备');
    }
    if (!_nameConnected(key) || !_supportsNameChange(key)) return false;
    final revision = grant['nameRevision'];
    final label = _contactLabel(grant['pendingName']);
    final Json result;
    try {
      result = await remote(key, 'contact-name', {
        'version': _contactNameProtocol,
        'revision': revision,
        'name': label,
      }).timeout(const Duration(seconds: 8));
    } catch (error) {
      if (_temporary(error) || !_nameConnected(key)) return false;
      rethrow;
    }
    if (!identical(grant, trusted[key]) ||
        _stopping ||
        grant['nameRevision'] != revision ||
        result['revision'] != revision ||
        result['version'] != _contactNameProtocol ||
        result['name'] is! String) {
      return false;
    }
    // The recipient may have subsequently changed its own name. In that case
    // a duplicate receipt reports the real current label, not the stale edit.
    final actual = cleanName(result['name']);
    grant.remove('pendingName');
    grant['peer']['name'] = actual;
    peers[key]?['name'] = actual;
    peers[key]?['stats']?['name'] = actual;
    try {
      await persist();
    } catch (_) {
      _saveSoon();
    }
    return true;
  }

  // Mesh authenticates the peer and its pairing token before dispatch here.
  Future<void> _receiveContactName(HttpRequest request, String key) async {
    final grant = trusted[key], endpoint = server;
    const invalid = FormatException('设备改名请求无效');
    if (request.method != 'POST' ||
        request.uri.hasQuery ||
        key == id ||
        grant is! Json ||
        endpoint == null) {
      throw invalid;
    }
    final input = await body(request, limit: 1024);
    final revision = input['revision'];
    if (input.length != 3 ||
        input['version'] != _contactNameProtocol ||
        revision is! int ||
        revision <= 0) {
      throw invalid;
    }
    final label = _contactLabel(input['name']);
    await _nameJob<void>('incoming', () async {
      if (_stopping ||
          !active ||
          server != endpoint ||
          !identical(grant, trusted[key])) {
        throw invalid;
      }
      final seen = grant['receivedNameRevision'] as int? ?? 0;
      if (revision > seen) {
        final previous = name;
        grant['receivedNameRevision'] = revision;
        settings['name'] = label;
        try {
          // Persist both changes atomically before acknowledging them. This
          // only changes the application identity, never the OS hostname.
          await persist();
        } catch (_) {
          if (name == label) settings['name'] = previous;
          grant['receivedNameRevision'] = seen;
          request.response.statusCode = HttpStatus.serviceUnavailable;
          reply(request.response, {'error': '设备名称暂时无法保存'});
          return;
        }
        broadcast();
      }
      reply(request.response, {
        'version': _contactNameProtocol,
        'revision': revision,
        'name': name,
      });
    });
  }
}
