part of 'documents.dart';

class _WorkbookView extends StatefulWidget {
  const _WorkbookView(this.book);
  final Workbook book;
  @override
  State<_WorkbookView> createState() => _WorkbookState();
}

class _WorkbookState extends State<_WorkbookView> {
  int current = 0;
  String? address;
  Cell? selected;

  @override
  Widget build(BuildContext context) {
    final book = widget.book;
    final sheet = book.sheets[current];
    return Column(
      children: [
        _bar([
          if (address != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Text(
                address!,
                style: TextStyle(color: ui.blue, fontWeight: FontWeight.w600),
              ),
            ),
          if (selected != null) ...[
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Text(
                  selected!.formula.isEmpty
                      ? selected!.value
                      : '=${selected!.formula}    →    ${selected!.value}',
                  style: _mono,
                ),
              ),
            ),
            _button(
              '复制单元格',
              LucideIcons.copy,
              () => Clipboard.setData(ClipboardData(text: selected!.value)),
            ),
          ] else
            _note(
              'Excel  ·  ${sheet.rows.length} 行数据  ·  ${book.partial ? "仅显示部分数据" : "点按单元格查看内容"}',
            ),
        ]),
        Expanded(
          child: sheet.rows.isEmpty
              ? _message('工作表为空')
              : LayoutBuilder(
                  builder: (context, box) {
                    final width = math.max(
                      box.maxWidth,
                      56 + sheet.columns * 130.0,
                    );
                    return SingleChildScrollView(
                      key: ValueKey(current),
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(
                        width: width,
                        child: Column(
                          children: [
                            Row(
                              children: [
                                _cell('', header: true, number: true),
                                for (int c = 0; c < sheet.columns; c++)
                                  _cell(columnName(c), header: true),
                              ],
                            ),
                            Expanded(
                              child: ListView.builder(
                                itemCount: sheet.rows.length,
                                itemExtent: 48,
                                itemBuilder: (_, index) {
                                  final row = sheet.rows[index];
                                  return Row(
                                    children: [
                                      _cell(
                                        row.number.toString(),
                                        header: true,
                                        number: true,
                                      ),
                                      for (int c = 0; c < sheet.columns; c++)
                                        _cell(
                                          row.cells[c]?.value ?? '',
                                          key: '${columnName(c)}${row.number}',
                                          cell: row.cells[c],
                                        ),
                                    ],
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
        Container(
          height: 51,
          decoration: BoxDecoration(
            color: ui.mist,
            border: Border(top: _line),
          ),
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            itemCount: book.sheets.length,
            itemBuilder: (_, i) => CupertinoButton(
              padding: EdgeInsets.zero,
              onPressed: () => setState(() {
                current = i;
                selected = null;
                address = null;
              }),
              child: Container(
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 18),
                decoration: BoxDecoration(
                  color: i == current ? ui.white : null,
                  border: i == current
                      ? Border(bottom: BorderSide(color: ui.blue, width: 3))
                      : null,
                ),
                child: Text(
                  book.sheets[i].name,
                  style: TextStyle(
                    fontFamily: _documentFamily,
                    fontSize: 15,
                    color: i == current ? ui.blue : ui.sub,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _cell(
    String value, {
    String? key,
    Cell? cell,
    bool header = false,
    bool number = false,
  }) {
    final active = key != null && address == key;
    final box = Container(
      height: header ? 40 : 48,
      width: number ? 56 : null,
      alignment: header ? Alignment.center : Alignment.centerLeft,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        border: active
            ? Border.all(color: ui.blue, width: 1.5)
            : Border(right: _line, bottom: _line),
        color: active
            ? ui.pale
            : header
            ? ui.mist
            : ui.white,
      ),
      child: Text(
        value,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: header ? _caption : const TextStyle(fontSize: 14),
      ),
    );
    if (number) return box;
    return Expanded(
      child: header
          ? box
          : GestureDetector(
              onTap: () => setState(() {
                address = key;
                selected = cell ?? (value: '', formula: '');
              }),
              child: box,
            ),
    );
  }
}
