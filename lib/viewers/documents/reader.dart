part of 'documents.dart';

class _Reader extends StatefulWidget {
  const _Reader(this.source);
  final TextPreview source;
  @override
  State<_Reader> createState() => _ReaderState();
}

class _ReaderState extends State<_Reader> {
  late bool rendered = widget.source.markdown != null;
  late bool wrap = widget.source.language == 'plaintext';
  final vertical = ScrollController();
  final horizontal = ScrollController();
  final input = TextEditingController();
  bool searching = false;
  final hits = <int>[];
  int hit = 0;

  @override
  void dispose() {
    vertical.dispose();
    horizontal.dispose();
    input.dispose();
    super.dispose();
  }

  void _find(String query) {
    hits.clear();
    final lines = widget.source.lines;
    final token = query.toLowerCase();
    if (token.isNotEmpty) {
      for (int i = 0; i < lines.length; i++) {
        if (lines[i].toLowerCase().contains(token)) hits.add(i);
      }
    }
    _go(0);
  }

  void _go(int index) {
    setState(() => hit = hits.isEmpty ? 0 : index % hits.length);
    if (hits.isEmpty || !vertical.hasClients) return;
    final row = hits[hit];
    final offset = _height * (row - 2);
    vertical.jumpTo(offset.clamp(0.0, vertical.position.maxScrollExtent));
    if (horizontal.hasClients) {
      final column = widget.source.lines[row].toLowerCase().indexOf(
        input.text.toLowerCase(),
      );
      final x =
          (column - 4) * MediaQuery.textScalerOf(context).scale(14) * 0.61;
      horizontal.jumpTo(x.clamp(0, horizontal.position.maxScrollExtent));
    }
  }

  double get _height =>
      math.max(26, MediaQuery.textScalerOf(context).scale(14) * 1.7);

  @override
  Widget build(BuildContext context) {
    final source = widget.source;
    final lines = source.lines;
    final label = source.language == 'plaintext' ? '文本' : source.language;
    return Column(
      children: [
        if (searching)
          _bar([
            Expanded(
              child: CupertinoSearchTextField(
                controller: input,
                autofocus: true,
                placeholder: '查找',
                backgroundColor: ui.white,
                itemColor: ui.sub,
                style: TextStyle(
                  fontFamily: _documentFamily,
                  color: ui.ink,
                  fontSize: 15,
                ),
                placeholderStyle: TextStyle(
                  fontFamily: _documentFamily,
                  color: ui.sub,
                  fontSize: 15,
                ),
                onChanged: _find,
                onSubmitted: (_) => _go(hit + 1),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(left: 6),
              child: Text(
                '${hits.isEmpty ? 0 : hit + 1}/${hits.length}',
                style: _caption,
              ),
            ),
            _button(
              '上一处',
              LucideIcons.chevronUp,
              hits.isEmpty ? null : () => _go(hit - 1),
            ),
            _button(
              '下一处',
              LucideIcons.chevronDown,
              hits.isEmpty ? null : () => _go(hit + 1),
            ),
            _button(
              '关闭查找',
              LucideIcons.x,
              () => setState(() {
                searching = false;
                input.clear();
                hits.clear();
              }),
            ),
          ])
        else
          _bar([
            _note(
              '$label  ·  ${lines.length} 行${source.truncated ? '（已截取）' : ''}',
            ),
            if (source.markdown != null)
              _button(
                rendered ? '查看源码' : '阅读模式',
                rendered ? LucideIcons.code : LucideIcons.bookOpen,
                () => setState(() => rendered = !rendered),
              ),
            if (!rendered)
              _button(
                '自动换行',
                LucideIcons.wrapText,
                () => setState(() => wrap = !wrap),
                selected: wrap,
              ),
            _button(
              '查找',
              LucideIcons.search,
              () => setState(() {
                searching = true;
                rendered = false;
              }),
            ),
            _button(
              '复制预览文本',
              LucideIcons.copy,
              () => Clipboard.setData(ClipboardData(text: lines.join('\n'))),
            ),
          ]),
        Expanded(
          child: SelectableRegion(
            selectionControls: cupertinoTextSelectionControls,
            child: rendered ? _markdown(source.markdown!) : _code(context),
          ),
        ),
      ],
    );
  }

  Widget _code(BuildContext context) {
    final source = widget.source;
    final softWrap = wrap && !searching;
    final list = ListView.builder(
      controller: vertical,
      itemCount: source.lines.length,
      itemExtent: softWrap ? null : _height,
      padding: const EdgeInsets.symmetric(vertical: 12),
      itemBuilder: (_, i) {
        final line = source.lines[i];
        final active = hits.isNotEmpty && hits[hit] == i;
        final children = searching && input.text.isNotEmpty
            ? _matches(line, input.text)
            : _highlight(line, source.language);
        return ColoredBox(
          color: active ? ui.pale : ui.white,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectionContainer.disabled(
                child: Container(
                  width: 60,
                  alignment: Alignment.centerRight,
                  padding: const EdgeInsets.only(right: 13),
                  child: Text(
                    '${i + 1}',
                    style: _mono.copyWith(
                      color: active ? ui.blue : ui.sub,
                      height: 1.65,
                    ),
                  ),
                ),
              ),
              Expanded(
                child: Text.rich(
                  TextSpan(children: children),
                  style: _mono.copyWith(height: 1.65),
                  softWrap: softWrap,
                ),
              ),
            ],
          ),
        );
      },
    );
    if (softWrap) return list;
    return LayoutBuilder(
      builder: (_, box) {
        final width = math.max(
          box.maxWidth,
          80 + MediaQuery.textScalerOf(context).scale(14) * _columns,
        );
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          controller: horizontal,
          child: SizedBox(width: width, child: list),
        );
      },
    );
  }

  late final int _columns = widget.source.lines.fold<int>(
    0,
    (longest, line) =>
        math.max(longest, line.length + 7 * '\t'.allMatches(line).length),
  );

  List<InlineSpan> _matches(String line, String query) {
    final result = <InlineSpan>[];
    int start = 0;
    for (final m in RegExp(
      RegExp.escape(query),
      caseSensitive: false,
    ).allMatches(line).take(256)) {
      result.add(TextSpan(text: line.substring(start, m.start)));
      result.add(
        TextSpan(
          text: m[0],
          style: TextStyle(
            color: ui.adaptive(0xff382800, 0xfffff2be),
            backgroundColor: ui.adaptive(0xffffe88c, 0xff695017),
          ),
        ),
      );
      start = m.end;
    }
    result.add(TextSpan(text: line.substring(start)));
    return result;
  }
}

List<InlineSpan> _highlight(String raw, String language) {
  if (raw.isNotEmpty && raw.length <= 1024 && language != 'plaintext') {
    try {
      final nodes = hl.highlight.parse(raw, language: language).nodes;
      if (nodes != null) return nodes.map(_token).toList();
    } catch (_) {
      // A malformed snippet can always fall back to plain text.
    }
  }
  return [TextSpan(text: raw)];
}

InlineSpan _token(hl.Node node) {
  final color = switch (node.className) {
    'keyword' ||
    'selector-tag' ||
    'meta' => ui.adaptive(0xff8132ab, 0xffd5aaff),
    'string' ||
    'regexp' ||
    'template-variable' => ui.adaptive(0xff096953, 0xff8ce4bf),
    'comment' || 'quote' => ui.adaptive(0xff586c82, 0xffa1b2ca),
    'class' ||
    'type' ||
    'title' ||
    'built_in' => ui.adaptive(0xff145ecb, 0xff8bbdff),
    'number' || 'literal' || 'symbol' => ui.adaptive(0xffa44a12, 0xffffbc82),
    'attr' ||
    'name' ||
    'tag' ||
    'selector-class' => ui.adaptive(0xffb02457, 0xffffa5bf),
    _ => null,
  };
  return TextSpan(
    text: node.value,
    style: color == null ? null : TextStyle(color: color),
    children: node.children?.map(_token).toList(),
  );
}

Widget _markdown(List<md.Node> nodes) => Center(
  child: ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: 840),
    child: ListView.separated(
      padding: const EdgeInsets.fromLTRB(22, 22, 22, 48),
      itemCount: nodes.length,
      separatorBuilder: (_, _) => const SizedBox(height: 14),
      itemBuilder: (_, i) => _block(nodes[i]),
    ),
  ),
);

Widget _block(md.Node node) {
  if (node is! md.Element) return Text(node.textContent);
  final children = node.children ?? const [];
  final tag = node.tag;
  switch (tag) {
    case 'hr':
      return ui.line;
    case 'pre':
      final code = children.firstOrNull;
      final lang = code is md.Element
          ? code.attributes['class']?.replaceFirst('language-', '')
          : null;
      return Container(
        decoration: BoxDecoration(
          color: ui.mist,
          borderRadius: BorderRadius.circular(8),
        ),
        padding: const EdgeInsets.all(14),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Text.rich(
            TextSpan(
              children: _highlight(
                node.textContent.trimRight(),
                lang ?? 'plaintext',
              ),
            ),
            style: _mono.copyWith(height: 1.6),
          ),
        ),
      );
    case 'blockquote':
      return Container(
        decoration: BoxDecoration(
          border: Border(left: BorderSide(color: ui.blue, width: 3)),
        ),
        padding: const EdgeInsets.only(left: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children.map(_block).toList(),
        ),
      );
    case 'ul' || 'ol':
      final start = int.tryParse(node.attributes['start'] ?? '') ?? 1;
      return Column(
        children: [
          for (final e in children.indexed)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 32,
                  child: Text(
                    tag == 'ol' ? '${e.$1 + start}.' : '  •',
                    style: TextStyle(color: ui.blue, height: 1.8),
                  ),
                ),
                Expanded(child: _block(e.$2)),
              ],
            ),
        ],
      );
    case 'table':
      final rows = children
          .whereType<md.Element>()
          .expand((node) => node.children ?? <md.Node>[])
          .whereType<md.Element>();
      return SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final row in rows.indexed)
              Row(
                children: [
                  for (final cell in row.$2.children ?? const <md.Node>[])
                    Container(
                      width: 156,
                      alignment: Alignment.centerLeft,
                      constraints: const BoxConstraints(minHeight: 44),
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: row.$1 == 0 ? ui.mist : null,
                        border: Border(bottom: _line, right: _line),
                      ),
                      child: Text.rich(_inline(cell)),
                    ),
                ],
              ),
          ],
        ),
      );
    default:
      final level = RegExp(r'^h([1-6])$').firstMatch(tag);
      return Text.rich(
        _inline(node),
        style: TextStyle(
          height: level == null ? 1.7 : 1.35,
          fontWeight: level == null ? FontWeight.w400 : FontWeight.w600,
          fontSize: level == null
              ? 16
              : math.max(17, 30 - 3 * double.parse(level[1]!)),
        ),
      );
  }
}

// Display links as text only. Opening an untrusted document must not issue
// network requests or launch external applications.
InlineSpan _inline(md.Node node) {
  if (node is! md.Element) return TextSpan(text: node.textContent);
  if (node.tag == 'br') return const TextSpan(text: '\n');
  if (node.tag == 'img') {
    return TextSpan(
      text: '〔图片 · ${node.attributes['alt'] ?? ''}〕',
      style: _caption,
    );
  }
  if (node.tag == 'input') {
    return TextSpan(text: node.attributes.containsKey('checked') ? '☑ ' : '☐ ');
  }
  return TextSpan(
    style: switch (node.tag) {
      'strong' => const TextStyle(fontWeight: FontWeight.bold),
      'em' => const TextStyle(fontStyle: FontStyle.italic),
      'del' => const TextStyle(decoration: TextDecoration.lineThrough),
      'code' => _mono.copyWith(
        color: ui.adaptive(0xffa12851, 0xffffa5bf),
        backgroundColor: ui.mist,
      ),
      'a' => TextStyle(color: ui.blue),
      _ => null,
    },
    children: node.children?.map(_inline).toList(),
  );
}
