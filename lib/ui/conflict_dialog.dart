part of '../main.dart';

extension _Conflicts on _Workspace {
  // A native drag ticket is single-use. Resolve the engine's pending batch
  // rather than resubmitting its source paths after each decision.
  Future<J?> _copyWithConflicts(String op, J args) async {
    final call = widget.call;
    final request = await run(op, {...args, 'ask': true});
    final pending = request?['pending'];
    if (request == null || pending is! String) return request;
    var submitted = false;
    try {
      if (!mounted) return null;
      final conflicts = List<J>.from(request['conflicts']);
      if (conflicts.isEmpty) return null;
      final target = args['to'] ?? args['device'] ?? me['id'];
      final name = device(target)?['name'] ?? '目标设备';
      final folder = args['folder'] ?? args['newName'] ?? '';
      final choices = await _resolveConflicts(
        conflicts,
        '$name / ${folder.isEmpty ? '共享目录' : folder}',
      );
      if (choices == null || !mounted) return null;
      submitted = true;
      final result = await run('resolveDrop', {
        'pending': pending,
        'choices': choices,
      });
      if (result?['count'] == 0) info('已跳过 ${result!['skipped']} 项，目标文件未变更');
      return result;
    } finally {
      if (!submitted) {
        try {
          await call('resolveDrop', {'pending': pending, 'cancel': true});
        } catch (_) {
          // An expired ticket no longer has a pending batch to cancel.
        }
      }
    }
  }

  Future<Map<String, String>?> _resolveConflicts(
    List<J> conflicts,
    String destination,
  ) {
    final choices = <String, String>{};
    var position = 0;
    var choice = 'keep';
    var applyRest = false;
    String keyOf(J c) => c['index'].toString();
    bool canApply() =>
        choice != 'replace' ||
        conflicts.skip(position).every((c) => c['canReplace'] == true);

    Widget details(String label, J file) => Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          txt(label, size: 12, c: sub),
          tiny,
          txt(file['dir'] == true ? '文件夹' : bytes(file['size']), bold: true),
          txt(when(file['time']), size: 12, c: sub, lines: 2),
        ],
      ),
    );

    return popup<Map<String, String>>(
      '目标位置存在同名项',
      (ctx, update) {
        final item = conflicts[position];
        final existing = item['existing'] as J;
        final remaining = conflicts.length - position;
        final canReplace = item['canReplace'] == true;
        final directory = existing['dir'] == true;
        Widget option(
          String key,
          IconData icon,
          String label,
          String subtitle, {
          bool enabled = true,
        }) {
          final selected = key == choice;
          final color = !enabled
              ? sub
              : key == 'replace'
              ? red
              : blue;
          return Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Hit(
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                decoration: BoxDecoration(
                  color: selected ? pale : null,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: selected ? (paperMode ? ink : color) : edge,
                  ),
                ),
                child: Row(
                  children: [
                    Icon(icon, size: 19, color: paperMode ? ink : color),
                    gap,
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          txt(label, bold: true, c: enabled ? ink : sub),
                          txt(subtitle, size: 12, c: sub, lines: 3),
                        ],
                      ),
                    ),
                    tiny,
                    Icon(
                      selected ? I.circleCheck : I.circle,
                      size: 18,
                      color: selected ? color : sub,
                    ),
                  ],
                ),
              ),
              enabled
                  ? () => update(() {
                      choice = key;
                      if (!canApply()) applyRest = false;
                    })
                  : null,
              hint: label,
            ),
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 2, 4, 10),
              child: Row(
                children: [
                  FileArt(item, size: 35),
                  gap,
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        txt(item['name'], bold: true, size: 15, lines: 3),
                        txt(destination, c: sub, size: 12, lines: 2),
                      ],
                    ),
                  ),
                  if (conflicts.length > 1) ...[
                    tiny,
                    txt(
                      '${position + 1} / ${conflicts.length}',
                      c: blue,
                      bold: true,
                      size: 12,
                    ),
                  ],
                ],
              ),
            ),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: box(color: canvasTone, r: 10),
              child: Row(
                children: [
                  details('传入项目', item),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Icon(I.arrowRight, color: sub, size: 16),
                  ),
                  details('目标已有', existing),
                ],
              ),
            ),
            tiny,
            option('keep', I.copyPlus, '保留两份', '新名称  ${item['suggestion']}'),
            option(
              'replace',
              I.replace,
              '替换目标',
              !canReplace
                  ? '此项目不支持安全替换，请保留两份或跳过'
                  : directory
                  ? '整体替换文件夹，不合并。原文件夹将移入回收站。'
                  : '原文件将移入目标设备的回收站',
              enabled: canReplace,
            ),
            option('skip', I.skipForward, '跳过', '不传输此项，保留目标原件'),
            if (remaining > 1) ...[
              tiny,
              Hit(
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 9,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        applyRest ? I.squareCheck : I.square,
                        color: canApply() ? blue : sub,
                        size: 18,
                      ),
                      gap,
                      Expanded(
                        child: txt(
                          canApply()
                              ? '应用到剩余 $remaining 个冲突'
                              : '部分项目无法替换，请逐项选择',
                          size: 13,
                          c: canApply() ? ink : sub,
                          lines: 2,
                        ),
                      ),
                    ],
                  ),
                ),
                canApply() ? () => update(() => applyRest = !applyRest) : null,
                hint: '应用到剩余冲突',
              ),
            ],
          ],
        );
      },
      footer: (ctx, update) {
        final last = applyRest || position == conflicts.length - 1;
        final replacing =
            choice == 'replace' ||
            conflicts.take(position).any((c) => choices[keyOf(c)] == 'replace');
        return Row(
          children: [
            if (position > 0)
              iconBtn(
                I.chevronLeft,
                '上一项',
                () => update(() {
                  position--;
                  choice = choices[keyOf(conflicts[position])] ?? 'keep';
                  applyRest = false;
                }),
              ),
            button(I.x, '取消', () => Navigator.pop(ctx)),
            gap,
            Expanded(
              child: _primary(
                last ? I.check : I.arrowRight,
                !last
                    ? '下一项'
                    : replacing
                    ? '确认替换'
                    : '确认',
                () {
                  choices[keyOf(conflicts[position])] = choice;
                  if (applyRest && canApply()) {
                    for (final entry in conflicts.skip(position)) {
                      choices[keyOf(entry)] = choice;
                    }
                  }
                  if (last) {
                    Navigator.pop(ctx, choices);
                  } else {
                    update(() {
                      position++;
                      choice = choices[keyOf(conflicts[position])] ?? 'keep';
                    });
                  }
                },
              ),
            ),
          ],
        );
      },
    );
  }
}
