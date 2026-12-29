part of '../main.dart';

extension _SharedFiles on _Workspace {
  List<J> get _sharedFiles => List<J>.from(state['sharedFiles'] ?? const []);

  // The engine owns the files. Locally remember only which paths have already
  // prompted, so a failed request or closing the pairing flow won't loop.
  void _syncSharedFiles() {
    // An inbox operation in flight may omit the inbox from a snapshot.
    if (_handlingShared) return;
    final pending = _sharedFiles;
    if (pending.isEmpty) {
      _promptedShares.clear();
      _shareNeedsPair = false;
    }
    _promptedShares.retainAll(pending.map((f) => f['path'] as String));
    final resume = _shareNeedsPair && pairedDevices.isNotEmpty;
    if (!resume && pending.every((f) => _promptedShares.contains(f['path']))) {
      if (_shareNotice != null && ModalRoute.of(context)?.isCurrent == true) {
        info(_shareNotice!);
        _shareNotice = null;
      }
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          devices.isEmpty ||
          _handlingShared ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.hidden ||
          _pairing ||
          _pendingPair() != null ||
          ModalRoute.of(context)?.isCurrent != true ||
          _drag.payload != null ||
          _drag.hover.value != null ||
          FocusManager.instance.primaryFocus?.context
                  ?.findAncestorWidgetOfExactType<EditableText>() !=
              null) {
        return;
      }
      unawaited(_sendSharedFiles());
    });
  }

  Future<void> _sendSharedFiles({bool retry = false}) async {
    if (_handlingShared) return;
    final resume = retry || _shareNeedsPair && pairedDevices.isNotEmpty;
    // Only act on the paths presented to the user. Another Android intent
    // arriving while the picker is open must not join the current send.
    final items = _sharedFiles
        .where((f) => resume || !_promptedShares.contains(f['path']))
        .take(512)
        .toList();
    if (items.isEmpty) return;
    final paths = items.map((e) => e['path'] as String).toList();
    _promptedShares.addAll(paths);
    _handlingShared = true;
    if (resume) _shareNeedsPair = false;
    try {
      final choice = await _pickRecipients(
        items,
        shared: true,
        allowOffline: true,
      );
      if (!mounted) return;
      if (choice.action == 'add') {
        _shareNeedsPair = true;
        await addDevice();
        if (mounted && pairedDevices.isEmpty) {
          info('已保留分享，可在「聊天」继续发送');
        }
      } else if (choice.action == 'send') {
        final origin = here;
        final result = await run('sendShared', {
          'devices': choice.ids.toList(),
          'paths': paths,
        });
        if (!mounted || result == null) return;
        if (chatOnly) {
          if (here == origin &&
              choice.ids.length == 1 &&
              ModalRoute.of(context)?.isCurrent == true) {
            go('chat', id: choice.ids.single);
          } else {
            info('已添加到 ${choice.ids.length} 个会话');
          }
        } else if (here == origin &&
            page == 'devices' &&
            ModalRoute.of(context)?.isCurrent == true) {
          go('tasks');
        } else {
          info('已加入传输列表');
        }
      } else {
        await run('dismissShared', {'paths': paths});
      }
    } finally {
      _handlingShared = false;
      if (mounted) {
        updateUI(() {});
        _syncSharedFiles();
      }
    }
  }
}
