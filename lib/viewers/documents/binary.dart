part of 'documents.dart';

class _ByteView extends StatelessWidget {
  const _ByteView(this.preview);
  final BinaryPreview preview;

  @override
  Widget build(BuildContext context) {
    final data = preview.bytes;
    final size = preview.totalBytes > data.length
        ? '仅显示前 ${data.length >> 10} KiB，共 ${ui.bytes(preview.totalBytes)}'
        : '${data.length} 字节';
    return Column(
      children: [
        _bar([_note('原始字节  ·  只读  ·  $size')]),
        Expanded(
          child: SelectableRegion(
            selectionControls: cupertinoTextSelectionControls,
            child: LayoutBuilder(
              builder: (_, bounds) {
                final scale = MediaQuery.textScalerOf(context);
                final font = _mono.copyWith(fontSize: 13, height: 1.4);
                // Use actual glyph metrics so Windows font fallback, text scaling
                // and Android monospace all keep the columns aligned.
                final ruler = TextPainter(
                  text: TextSpan(text: '0' * 16, style: font),
                  textDirection: TextDirection.ltr,
                  textScaler: scale,
                )..layout();
                final unit = ruler.width / 16;
                final line = math.max(29.0, ruler.height + 8);
                ruler.dispose();
                final perRow = bounds.maxWidth < 70 * unit + 60 ? 8 : 16;
                final offsetWidth = 8 * unit + 24;
                final hexWidth = perRow * 3 * unit + 20;
                final width = math.max(
                  bounds.maxWidth,
                  offsetWidth + hexWidth + perRow * unit + 24,
                );
                Widget row(
                  String offset,
                  String hex,
                  String chars, {
                  bool header = false,
                }) {
                  Widget cell(String text, double? width, Color color) =>
                      Container(
                        width: width,
                        alignment: Alignment.centerLeft,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        child: Text(
                          text,
                          maxLines: 1,
                          softWrap: false,
                          style: header
                              ? _caption
                              : font.copyWith(color: color),
                        ),
                      );
                  return Row(
                    children: [
                      cell(offset, offsetWidth, ui.blue),
                      cell(hex, hexWidth, ui.ink),
                      Expanded(child: cell(chars, null, ui.sub)),
                    ],
                  );
                }

                return SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: SizedBox(
                    width: width,
                    child: Column(
                      children: [
                        Container(
                          height: line + 8,
                          decoration: BoxDecoration(
                            color: ui.mist,
                            border: Border(bottom: _line),
                          ),
                          child: row('偏移量', '十六进制', 'ASCII', header: true),
                        ),
                        Expanded(
                          child: ListView.builder(
                            itemCount: (data.length + perRow - 1) ~/ perRow,
                            itemExtent: line,
                            itemBuilder: (_, i) {
                              final start = i * perRow;
                              final chunk = Uint8List.sublistView(
                                data,
                                start,
                                math.min(start + perRow, data.length),
                              );
                              final offset = start
                                  .toRadixString(16)
                                  .padLeft(8, '0')
                                  .toUpperCase();
                              final hex = chunk
                                  .map(
                                    (b) => b.toRadixString(16).padLeft(2, '0'),
                                  )
                                  .join(' ')
                                  .toUpperCase();
                              final chars = String.fromCharCodes(
                                chunk.map((b) => b >= 32 && b <= 126 ? b : 46),
                              );
                              return ColoredBox(
                                color: i.isEven ? ui.white : ui.mist,
                                child: row(offset, hex, chars),
                              );
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}
