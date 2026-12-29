part of '../main.dart';

// The workspace owns these while a conversation is off screen. Each operation
// stays bound to the original draft, even if a file picker outlives the view.
class _ChatDraft {
  final input = TextEditingController();
  final items = <J>[];
  Future<void> tail = Future.value();
  int pending = 0;
  bool sending = false;

  void insert(String value) {
    final old = input.value;
    final range = old.selection.isValid
        ? old.selection
        : TextSelection.collapsed(offset: old.text.length);
    input.value = TextEditingValue(
      text: old.text.replaceRange(range.start, range.end, value),
      selection: TextSelection.collapsed(offset: range.start + value.length),
    );
  }
}

extension _Composer on _ConversationState {
  void _showEmoji(bool visible, {bool keyboard = false}) {
    if (visible == _emojiOpen) return;
    if (visible && !_desktop) _focus.unfocus();
    host.updateUI(() {
      _emojiOpen = visible;
      host._closeEmoji = visible ? _dismissEmoji : null;
    });
    if (keyboard) _focus.requestFocus();
  }

  Future<void> _capture() async {
    _showEmoji(false);
    _focus.unfocus();
    if (!_desktop) host.info('授权后 3 秒截图，请切换到要截取的内容');
    await _addDraft('capture');
  }

  Future<void> _addDraft(String source, {Uint8List? inserted, String? mime}) {
    final ext = mime == 'image/jpeg' ? 'jpg' : mime?.split('/').last ?? 'png';
    return _queueDraft('chatDraftAdd', {
      'source': source,
      if (inserted != null) ...{'name': '粘贴图片.$ext', 'bytes': inserted},
    });
  }

  Future<void> _queueDraft(String op, J args) {
    final owner = host, id = peer, draft = _draft;
    final call = widget.call;
    if (draft.sending) return Future.value();
    bool current() => owner.mounted && owner._chatDrafts[id] == draft;
    owner.updateUI(() => draft.pending++);
    draft.tail = draft.tail.then((_) async {
      try {
        if (!current()) return;
        final result = await call(op, {'device': id, ...args});
        if (!current()) return;
        if (op == 'chatDraftRemove') {
          draft.items.removeWhere((e) => e['token'] == args['token']);
        } else if (result['text'] case final String text) {
          draft.insert(text);
        } else {
          final added = List<J>.from(result['items'] ?? []);
          draft.items.addAll(added);
          if (mounted && added.isNotEmpty) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && _draftScroll.hasClients) {
                _draftScroll.jumpTo(_draftScroll.position.maxScrollExtent);
              }
            });
          }
        }
        if (mounted &&
            _desktop &&
            !_library &&
            !_selecting &&
            (args['source'] == 'capture' || args['source'] == 'picker')) {
          _focus.requestFocus();
        }
      } catch (e) {
        if (current()) owner.info(errorText(e));
      } finally {
        owner.updateUI(() => draft.pending--);
      }
    });
    return draft.tail;
  }

  Future<void> _send(J data) async {
    final owner = host, id = peer, draft = _draft;
    if (draft.sending || draft.pending > 0) return;
    final text = data['text'] as String?;
    final tokens = [
      if (text != null)
        for (final item in draft.items) item['token'] as String,
    ];
    if (text != null && text.trim().isEmpty && tokens.isEmpty) return;
    if (text != null && text.length > 8000) {
      owner.info('单条消息不能超过 8000 个字符');
      return;
    }
    _showEmoji(false);
    owner.updateUI(() => draft.sending = true);
    final result = await owner.run(
      tokens.isEmpty ? 'chatSend' : 'chatDraftSend',
      {'device': id, ...data, if (tokens.isNotEmpty) 'tokens': tokens},
    );
    if (!owner.mounted || owner._chatDrafts[id] != draft) return;
    owner.updateUI(() => draft.sending = false);
    if (result == null || result['count'] == 0) return;
    final sent = Set<String>.from(result['sent'] ?? const []);
    draft.items.removeWhere((item) => sent.contains(item['token']));
    if (draft.input.text == text &&
        (tokens.isEmpty ||
            result['textSent'] == true ||
            text!.trim().isEmpty)) {
      draft.input.clear();
    }
    if (result['error'] case final String warning) owner.info(warning);
    if (!mounted) return;
    if (text != null && _desktop && !_library && !owner.searchFocus.hasFocus) {
      _focus.requestFocus();
    }
    if (_anchor != null) {
      owner._returnToLatest(id);
    } else {
      await _fetch();
      if (mounted && _scroll.hasClients) _scroll.jumpTo(0);
    }
  }

  Future<void> _previewDraft(J item) async {
    _focus.unfocus();
    try {
      final result = await widget.call('chatDraftPreview', {
        'device': peer,
        'token': item['token'],
      });
      if (mounted) {
        await host._viewer(item['name'], item['size'], result, false, null);
      }
    } catch (e) {
      if (mounted) host.info(errorText(e));
    }
  }

  Widget _attachmentStrip(bool compact) {
    final height = compact ? 52.0 : 78.0;
    return SizedBox(
      key: const ValueKey('draft-items'),
      height: height,
      child: Row(
        children: [
          Expanded(
            child: CupertinoScrollbar(
              controller: _draftScroll,
              thumbVisibility: _desktop,
              child: SingleChildScrollView(
                controller: _draftScroll,
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.all(4),
                child: Row(
                  children: [
                    for (final item in _draft.items)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: _attachmentCard(item, height - 8),
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (_draft.pending > 0)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: CupertinoActivityIndicator(animating: !reduceMotion),
            )
          else if (_draft.items.length > 1)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: txt('${_draft.items.length}/40', size: 12, c: sub),
            ),
        ],
      ),
    );
  }

  Widget _attachmentCard(J item, double size) {
    final String name = item['name'];
    final data = item['thumbnail'];
    final length = item['durationMs'];
    final video = chatFileType(name) == 'video';
    final label = '$name · ${bytes(item['size'])}';
    final preview =
        _isPhotoVideo(item) &&
        supportsMedia(name) &&
        !(host.me['platform'] == 'Windows' && isWindowsPlaybackFile(name));
    final fallback = SizedBox.square(
      dimension: size,
      child: Center(child: FileArt(item, size: 32)),
    );
    return Stack(
      key: ValueKey('draft-${item['token']}'),
      children: [
        Padding(
          padding: const EdgeInsets.only(right: 8),
          child: hoverTip(
            label,
            Hit(
              ClipRRect(
                borderRadius: BorderRadius.circular(9),
                child: ColoredBox(
                  color: mist,
                  child: Row(
                    children: [
                      if (data is Uint8List)
                        Image.memory(
                          data,
                          width: size,
                          height: size,
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) => fallback,
                        )
                      else
                        fallback,
                      if (data == null)
                        SizedBox(
                          width: 112,
                          child: Padding(
                            padding: const EdgeInsets.only(right: 14),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                txt(name, size: 12),
                                txt(bytes(item['size']), size: 11, c: sub),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              preview ? () => _previewDraft(item) : null,
              hint: label,
            ),
          ),
        ),
        if (video && data != null)
          Positioned(
            left: 4,
            bottom: 3,
            child: IgnorePointer(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
                decoration: box(
                  r: 4,
                  color: const Color(0x99000000),
                  border: false,
                ),
                child: Row(
                  children: [
                    const Icon(I.play, size: 11, color: Color(0xffffffff)),
                    if (length is int)
                      txt(
                        _videoLength(length),
                        size: 10,
                        c: const Color(0xffffffff),
                      ),
                  ],
                ),
              ),
            ),
          ),
        Positioned(
          right: 0,
          top: 0,
          child: hoverTip(
            '移除 $name',
            Hit(
              Container(
                width: 26,
                height: 26,
                alignment: Alignment.center,
                decoration: box(color: sheetTone, r: 14),
                child: Icon(I.x, size: 15, color: ink),
              ),
              _sending
                  ? null
                  : () => _queueDraft('chatDraftRemove', {
                      'token': item['token'],
                    }),
              hint: '移除 $name',
            ),
          ),
        ),
      ],
    );
  }
}

const _emojiGroups = {
  '常用': '😀😂🥹😊😍😎🤔😭😅🥳👍👋👏🤝🙏💪👌✌️❤️💙🔥🎉✨🌹☕🍻🎁🚀💯✅❌⭐',
  '笑脸':
      '😀😃😄😁😆😅🤣😂🙂🙃😉😊😇🥰😍🤩😘😋😜🤪🤗🤭🤫🤔🫡😐😶😏🙄😬😮‍💨😌😴🤤😷🤒🥵🥶🤯🥳😎🤓🧐😮😲🥺🥹😢😭😱😓😩😤😡🤡👻',
  '手势':
      '👋🤚🖐️✋🖖👌🤌🤏✌️🤞🤟🤘🤙👈👉👆👇☝️👍👎✊👊🤛🤜👏🙌👐🤲🤝🙏💪✍️💅🤳👀🫶',
  '动物':
      '🐶🐱🐭🐹🐰🦊🐻🐼🐨🐯🦁🐮🐷🐸🐵🙈🙉🙊🐣🐧🐦🦆🦉🐺🐴🦄🐝🦋🐌🐞🐢🐙🐬🐳🐘🐾',
  '美食':
      '🍏🍎🍐🍊🍋🍌🍉🍇🍓🍑🍒🥭🍍🥥🥝🥑🍅🌽🍞🥐🍔🍟🍕🍜🍚🍣🥟🍙🍰🎂🍫🍬☕🍵🍺🥂',
  '符号':
      '❤️🧡💛💚💙💜🖤🤍💔💕💖💝💯💢💥💫💤🔥✨⚡🌈☀️🌙⭐❄️🎉🎊🎁🎈✅❌❓❗⚠️♻️⬆️⬇️➡️⬅️',
};

class _EmojiPanel extends StatefulWidget {
  const _EmojiPanel({required this.onPick, required this.height});
  final ValueChanged<String> onPick;
  final double height;
  @override
  State<_EmojiPanel> createState() => _EmojiPanelState();
}

class _EmojiPanelState extends State<_EmojiPanel> {
  String group = _emojiGroups.keys.first;

  @override
  Widget build(BuildContext context) {
    final symbols = _emojiGroups[group]!.characters.toList();
    return SizedBox(
      height: widget.height,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          line,
          SizedBox(
            height: 38,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (final label in _emojiGroups.keys)
                  Hit(
                    Container(
                      margin: const EdgeInsets.symmetric(
                        vertical: 4,
                        horizontal: 2,
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      alignment: Alignment.center,
                      decoration: group == label
                          ? box(color: mist, border: paperMode, r: 8)
                          : null,
                      child: txt(
                        label,
                        size: 13,
                        bold: label == group,
                        c: label == group ? blue : sub,
                      ),
                    ),
                    () => setState(() => group = label),
                  ),
              ],
            ),
          ),
          Expanded(
            child: GridView.builder(
              key: ValueKey(group),
              primary: false,
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 48,
                mainAxisExtent: 42,
              ),
              itemCount: symbols.length,
              itemBuilder: (_, i) => Hit(
                Center(
                  child: Text(
                    symbols[i],
                    textScaler: TextScaler.noScaling,
                    style: const TextStyle(
                      fontSize: 23,
                      fontFamilyFallback: [
                        'Segoe UI Emoji',
                        'Noto Color Emoji',
                        'Apple Color Emoji',
                      ],
                    ),
                  ),
                ),
                () => widget.onPick(symbols[i]),
                hint: '插入${symbols[i]}',
              ),
            ),
          ),
        ],
      ),
    );
  }
}
