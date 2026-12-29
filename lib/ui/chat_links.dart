import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';

import '../chat_types.dart' show chatLinks;
import 'kit.dart';

export '../chat_types.dart' show chatLinks;

class ChatMessageText extends StatefulWidget {
  const ChatMessageText({
    super.key,
    required this.text,
    required this.mine,
    required this.open,
  });
  final String text;
  final bool mine;
  final ValueChanged<String> open;

  @override
  State<ChatMessageText> createState() => _ChatMessageTextState();
}

class _ChatMessageTextState extends State<ChatMessageText> {
  final _taps = <int, TapGestureRecognizer>{};

  void _clear() {
    for (final tap in _taps.values) {
      tap.dispose();
    }
    _taps.clear();
  }

  @override
  void didUpdateWidget(ChatMessageText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) _clear();
  }

  @override
  void dispose() {
    _clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = widget.text;
    final base = style(15, widget.mine ? onAccent : ink);
    final spans = <InlineSpan>[];
    int at = 0;
    for (final part in chatLinks(text)) {
      final color = widget.mine
          ? onAccent
          : paperMode
          ? ink
          : blue;
      final linkStyle = base.copyWith(
        color: color,
        decoration: TextDecoration.underline,
        decorationColor: color,
      );
      if (part.start == 0 && part.end == text.length) {
        return MouseRegion(
          cursor: SystemMouseCursors.click,
          child: Semantics(
            link: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => widget.open(part.url),
              child: Text(text, style: linkStyle),
            ),
          ),
        );
      }
      if (part.start > at) {
        spans.add(TextSpan(text: text.substring(at, part.start)));
      }
      final tap = _taps.putIfAbsent(part.start, TapGestureRecognizer.new);
      tap.onTap = () => widget.open(part.url);
      spans.add(
        TextSpan(
          text: text.substring(part.start, part.end),
          style: linkStyle,
          recognizer: tap,
          mouseCursor: SystemMouseCursors.click,
        ),
      );
      at = part.end;
    }
    if (at == 0) return Text(text, style: base);
    if (at < text.length) spans.add(TextSpan(text: text.substring(at)));
    return Text.rich(TextSpan(children: spans), style: base);
  }
}
