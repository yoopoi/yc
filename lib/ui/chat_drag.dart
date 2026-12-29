part of '../main.dart';

// A drag never carries a path, an arbitrary payload or an OS file claim.
// The engine looks up the two IDs again when the user drops the message.
typedef _DraggedMessage = ({
  String source,
  List<String> ids,
  bool canForward,
  bool canExport,
});

Widget _contactDropTarget(_Workspace host, J contact, Widget child) {
  final String receiver = contact['id'];
  bool valid(_DraggedMessage drag) =>
      drag.canForward &&
      host.mounted &&
      drag.source == host.here.device &&
      drag.source != receiver &&
      (host.me['id'] == receiver || host.device(receiver)?['paired'] == true);
  return DragTarget<_DraggedMessage>(
    key: ValueKey('forward-target-$receiver'),
    onWillAcceptWithDetails: (details) => valid(details.data),
    onAcceptWithDetails: (details) async {
      final data = details.data;
      if (!valid(data)) return;
      final local = receiver == host.me['id'];
      final online = contact['online'] == true;
      final name = host._chatName(receiver);
      final result = await host.run('chatForward', {
        'device': data.source,
        if (data.ids.length == 1) 'id': data.ids.single else 'ids': data.ids,
        'devices': [receiver],
      });
      if (result == null || !host.mounted) return;
      final count = result['count'] as int? ?? 0;
      if (count != data.ids.length) {
        host.info('已转发 $count 条，${data.ids.length - count} 条失败，请检查会话和附件');
        return;
      }
      host.info(
        local
            ? '已保存到我的本地'
            : online
            ? '已转发给 $name'
            : '已加入队列，$name 上线后自动发送',
      );
    },
    builder: (_, candidates, _) => Stack(
      children: [
        child,
        if (candidates.isNotEmpty)
          Positioned.fill(
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(11),
                  color: paperMode ? null : blue.withValues(alpha: .12),
                  border: Border.all(width: 2, color: paperMode ? ink : blue),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

extension _ChatDrag on _ConversationState {
  bool _canDragOut(J m) =>
      m['kind'] == 'file' && (m['mine'] == true || m['state'] == 'complete');

  void _checkDragBoundary(DragUpdateDetails details) {
    final active = _currentDrag;
    final pointer = _dragPointer;
    if (!mounted || pointer == null || active == null || !active.canExport) {
      return;
    }
    final view = View.of(context);
    final client = Offset.zero & (view.physicalSize / view.devicePixelRatio);
    // The first MultiDrag update reports the original down point, even if the
    // first movement already crossed the window. Use the raw pointer position.
    if (client.contains(_dragPoint ?? details.globalPosition)) return;
    _currentDrag = null;
    _dragPointer = null;
    _dismissReceiverOverlay();
    // OLE consumes the physical mouse-up. Cancel Flutter's avatar and pending
    // contact drop before letting Explorer take over the gesture.
    WidgetsBinding.instance.cancelPointer(pointer);
    unawaited(_dragToDesktop(active));
  }

  Future<void> _dragToDesktop(_DraggedMessage drag) async {
    try {
      final result = await widget.call('chatDragOut', {
        'device': drag.source,
        'ids': drag.ids,
      });
      if (mounted && result['dropped'] == true && _selecting) _endSelection();
    } catch (error) {
      if (mounted) host.info(errorText(error));
    }
  }

  Widget _draggableMessage(J row, Widget child, [List<J>? group]) {
    final rows = group ?? (_selecting ? _selectedRows : [row]);
    if (rows.isEmpty) return child;
    final canExport = _dragOut && rows.every(_canDragOut);
    final canForward =
        (!_local || host.pairedDevices.isNotEmpty) && rows.every(_available);
    if (!canExport && !canForward) return child;
    final data = (
      source: peer,
      ids: [for (final item in rows) item['id'] as String],
      canForward: canForward,
      canExport: canExport,
    );
    final file = rows.every((item) => item['kind'] == 'file');
    final draggable = Draggable<_DraggedMessage>(
      data: data,
      allowedButtonsFilter: (buttons) => buttons == kPrimaryButton,
      maxSimultaneousDrags: 1,
      // In a touch conversation vertical movement must keep scrolling.
      affinity: _desktop ? null : Axis.horizontal,
      dragAnchorStrategy: pointerDragAnchorStrategy,
      rootOverlay: true,
      onDragUpdate: _dragOut ? _checkDragBoundary : null,
      onDragStarted: () {
        if (!mounted) return;
        _currentDrag = data;
        if (!canForward || host.wide || _receiverOverlay != null) return;
        _focus.unfocus();
        final panel = OverlayEntry(
          builder: (_) {
            if (!mounted) return const SizedBox.shrink();
            final options = [
              host.me,
              ...host.pairedDevices,
            ].where((d) => d['id'] != peer);
            return Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: SafeArea(
                bottom: false,
                child: Container(
                  margin: const EdgeInsets.all(8),
                  padding: const EdgeInsets.all(10),
                  decoration: box(color: sheetTone, r: 15),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      txt('拖到会话上转发', bold: true, c: ink, size: 13),
                      tiny,
                      SizedBox(
                        height: 76,
                        child: ListView(
                          scrollDirection: Axis.horizontal,
                          children: [
                            for (final d in options)
                              _contactDropTarget(
                                host,
                                d,
                                SizedBox(
                                  width: 84,
                                  height: 76,
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      host._avatar(d, selected: false),
                                      tiny,
                                      Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 4,
                                        ),
                                        child: txt(
                                          host._chatName(d['id']),
                                          size: 12,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
        _receiverOverlay = panel;
        Overlay.of(context, rootOverlay: true).insert(panel);
      },
      onDragEnd: (details) {
        _currentDrag = null;
        _dragPointer = null;
        _dismissReceiverOverlay();
        if (details.wasAccepted && _selecting) _endSelection();
      },
      feedback: Transform.translate(
        offset: const Offset(14, -47),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          constraints: const BoxConstraints(maxWidth: 210),
          decoration: box(r: 10, color: sheetTone),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(file ? I.file : I.messageSquare, color: blue, size: 17),
              gap,
              Flexible(
                child: txt(
                  rows.length > 1
                      ? _selectionSummary(rows)
                      : file
                      ? row['name']
                      : row['text'],
                  size: 13,
                  lines: 1,
                ),
              ),
            ],
          ),
        ),
      ),
      child: child,
    );
    if (!_dragOut) return draggable;
    return Listener(
      onPointerDown: (e) {
        if (e.buttons != kPrimaryButton || _currentDrag != null) return;
        _dragPointer = e.pointer;
        _dragPoint = e.position;
      },
      onPointerMove: (e) {
        if (e.pointer == _dragPointer) _dragPoint = e.position;
      },
      child: draggable,
    );
  }
}
