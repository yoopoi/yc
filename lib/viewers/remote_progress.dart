import 'dart:async';

import 'package:flutter/cupertino.dart';

import '../ui/kit.dart' as kit;

/// Only mounted while a remote document is being prepared for random access.
/// Never polls for local files or previously saved chat attachments.
class RemoteProgress extends StatefulWidget {
  RemoteProgress({
    required this.request,
    required this.call,
    required this.color,
    required this.child,
  }) : super(key: ValueKey(request));

  final String request;
  final Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)
  call;
  final Color color;
  final Widget child;

  @override
  State<RemoteProgress> createState() => _RemoteProgressState();
}

class _RemoteProgressState extends State<RemoteProgress> {
  Timer? _timer;
  int _received = 0, _total = 0;

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  void _schedule() {
    _timer = Timer(
      Duration(milliseconds: kit.reduceMotion ? 1200 : 400),
      _read,
    );
  }

  Future<void> _read() async {
    try {
      final data = await widget.call('viewerProgress', {
        'request': widget.request,
      });
      if (!mounted) return;
      if (data case {
        'received': int received,
        'total': int total,
      } when total > 0) {
        if (received != _received || total != _total) {
          setState(() {
            _received = received;
            _total = total;
          });
        }
        if (received >= total) return;
      }
    } catch (_) {
      // Only the original open request can report a definitive failure.
      return;
    }
    _schedule();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_received >= _total) return widget.child;
    final fraction = _received / _total;
    return Center(
      child: SizedBox(
        width: 216,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '正在读取远端文件  ${(fraction * 100).floor()}%',
              style: kit.style(14, widget.color),
            ),
            kit.gap,
            kit.bar(fraction),
            kit.gap,
            Text(
              '${kit.bytes(_received)} / ${kit.bytes(_total)}',
              style: kit.style(12, widget.color),
            ),
          ],
        ),
      ),
    );
  }
}
