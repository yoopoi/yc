import 'dart:convert';
import 'dart:typed_data';

/// Plain-text SRT and WebVTT. No markup from the peer is rendered as HTML.
class SubtitleTrack {
  SubtitleTrack._(this._cues) {
    var end = 0;
    for (final cue in _cues) {
      if (cue.end > end) end = cue.end;
      _latestEnd.add(end);
    }
  }

  final List<({int start, int end, String text})> _cues;
  final List<int> _latestEnd = [];

  factory SubtitleTrack.fromBytes(Uint8List bytes) {
    if (bytes.length >= 2) {
      final data = ByteData.sublistView(bytes);
      final bom = data.getUint16(0);
      if (bom == 0xfeff || bom == 0xfffe) {
        final order = bom == 0xfeff ? Endian.big : Endian.little;
        final units = Uint16List(bytes.length ~/ 2 - 1);
        for (var i = 0; i < units.length; i++) {
          units[i] = data.getUint16((i + 1) * 2, order);
        }
        return SubtitleTrack.parse(String.fromCharCodes(units));
      }
    }
    return SubtitleTrack.parse(utf8.decode(bytes));
  }

  static final _timing = RegExp(
    r'^(?:(\d{1,3}):)?([0-5]?\d):([0-5]\d)[.,](\d{1,3})\s*-->\s*'
    r'(?:(\d{1,3}):)?([0-5]?\d):([0-5]\d)[.,](\d{1,3})(?:\s|$)',
  );
  static final _tag = RegExp(r'<[^<>\n]{1,200}>|\{\\[^{}\n]{1,100}\}');
  static final _metadata = RegExp(r'^(NOTE|STYLE|REGION)(\s|$)');

  static int _time(RegExpMatch match, int i) =>
      (int.parse(match[i] ?? '0') * 3600 +
              int.parse(match[i + 1]!) * 60 +
              int.parse(match[i + 2]!)) *
          1000 +
      int.parse(match[i + 3]!.padRight(3, '0'));

  factory SubtitleTrack.parse(String source) {
    final cues = <({int start, int end, String text})>[];
    final lines = LineSplitter.split(source).iterator;
    while (lines.moveNext()) {
      final line = lines.current.trim();
      if (_metadata.hasMatch(line)) {
        while (lines.moveNext()) {
          if (lines.current.trim().isEmpty) break;
        }
        continue;
      }
      final timing = _timing.firstMatch(line);
      if (timing == null) continue;
      final start = _time(timing, 1);
      final end = _time(timing, 5);
      final body = StringBuffer();
      while (lines.moveNext()) {
        final part = lines.current.trim();
        if (part.isEmpty) break;
        if (body.length + part.length > 2048) continue;
        body.writeln(part);
      }
      final text = body
          .toString()
          .replaceAll(_tag, '')
          .replaceAll('&lt;', '<')
          .replaceAll('&gt;', '>')
          .replaceAll('&nbsp;', ' ')
          .replaceAll('&amp;', '&')
          .trim();
      if (text.isNotEmpty && start < end) {
        cues.add((start: start, end: end, text: text));
      }
      if (cues.length > 50000) throw const FormatException('字幕条数过多');
    }
    if (cues.isEmpty) throw const FormatException('找不到有效字幕');
    cues.sort((a, b) => a.start.compareTo(b.start));
    return SubtitleTrack._(cues);
  }

  /// Binary search also handles jumps to an earlier point in the movie.
  String at(Duration position) {
    final time = position.inMilliseconds;
    int low = 0, high = _cues.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (_cues[mid].start <= time) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    final active = <String>[];
    for (int i = low - 1; i >= 0 && _latestEnd[i] > time; i--) {
      if (_cues[i].end > time) active.add(_cues[i].text);
      if (active.length == 4) break;
    }
    return active.reversed.join('\n');
  }
}
