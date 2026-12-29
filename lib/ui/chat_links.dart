import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';

import 'kit.dart';

final _address = RegExp(
  r'''(?:https?://|www\.)[^\s<>"'\\\u0000-\u001f\u007f，。！？；：【】（）《》“”‘’、]+''',
  caseSensitive: false,
);
final _trailing = RegExp(r'[.,;!?:]+$');
final _prefix = RegExp(r'[a-zA-Z0-9_.@:/\\-]');

/// Indices refer to the original message. Copying and forwarding never use the
/// presentation text or the inferred scheme of a www link.
Iterable<({int start, int end, String url})> chatLinks(String text) sync* {
  for (final match in _address.allMatches(text)) {
    if (match.start > 0 && _prefix.hasMatch(text[match.start - 1])) continue;
    var display = match[0]!.replaceFirst(_trailing, '');
    for (final (left, right) in [('(', ')'), ('[', ']'), ('{', '}')]) {
      final excess =
          right.allMatches(display).length - left.allMatches(display).length;
      for (int i = 0; i < excess && display.endsWith(right); i++) {
        display = display.substring(0, display.length - 1);
      }
    }
    if (display.length > 4096 ||
        text.startsWith('\\', match.start + display.length)) {
      continue;
    }
    final url = display.toLowerCase().startsWith('www.')
        ? 'https://$display'
        : display;
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !uri.hasAuthority ||
        uri.userInfo.isNotEmpty ||
        uri.host.isEmpty ||
        uri.authority.contains('@') ||
        !const {'http', 'https'}.contains(uri.scheme) ||
        uri.port < 1 ||
        uri.port > 65535) {
      continue;
    }
    yield (
      start: match.start,
      end: match.start + display.length,
      url: uri.toString(),
    );
  }
}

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
