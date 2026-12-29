import 'dart:async';
import 'dart:convert';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show HitTestResult, kPrimaryButton;
import 'package:flutter/rendering.dart' show RenderMetaData;
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'bridge/android.dart'
    if (dart.library.js_interop) 'bridge/web.dart'
    as api;
import 'thumbnail_format.dart';
import 'chat_types.dart' show chatFileType;
import 'platforms.dart';
import 'bridge/drop_stub.dart'
    if (dart.library.js_interop) 'bridge/drop_web.dart';
import 'terminal/terminal.dart'
    if (dart.library.js_interop) 'bridge/no_terminal.dart';
import 'ui/kit.dart';
import 'ui/chat_links.dart';
import 'ui/nearby.dart';
import 'viewers/cad/cad_reader.dart';
import 'viewers/documents/documents.dart';
import 'viewers/media/media.dart';
import 'viewers/pdf/pdf_reader.dart';

part 'ui/devices.dart';
part 'ui/dashboard.dart';
part 'ui/files.dart';
part 'ui/thumbnails.dart';
part 'ui/file_tabs.dart';
part 'ui/file_panes.dart';
part 'ui/file_drop.dart';
part 'ui/folder_sync.dart';
part 'ui/conflict_dialog.dart';
part 'ui/dialogs.dart';
part 'ui/shared_files.dart';
part 'ui/pairing.dart';
part 'ui/terminal_access.dart';
part 'ui/chat.dart';
part 'ui/chat_composer.dart';
part 'ui/chat_library.dart';
part 'ui/chat_media.dart';
part 'ui/chat_history.dart';
part 'ui/chat_selection.dart';
part 'ui/chat_drag.dart';
part 'ui/messenger.dart';

typedef J = Map<String, dynamic>;
typedef Call = Future<J> Function(String, J);
typedef Place = ({String page, String device, String path});
typedef I = LucideIcons;
String errorText(Object e) =>
    e is FormatException ? e.message : '操作失败，请检查连接后重试';
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await api.initialize();
    _applyDisplay(await api.invoke('display', {}));
    runApp(SyncDesk(call: api.invoke));
  } catch (e) {
    runApp(CupertinoApp(home: Center(child: txt('启动失败  ${errorText(e)}'))));
  }
}

void _applyDisplay(J next) {
  appearance.value = next['theme'] ?? 'system';
  final mode = (eink: next['eink'] == true, power: next['powerSave'] == true);
  if (display.value != mode) {
    display.value = mode;
    if (!kIsWeb) {
      unawaited(
        const MethodChannel('syncdesk/native')
            .invokeMethod<void>('display', {
              'eink': mode.eink,
              'powerSave': mode.power,
            })
            .catchError((Object _) {}),
      );
    }
  }
}

class SyncDesk extends StatelessWidget {
  const SyncDesk({super.key, required this.call, this.home});
  final Widget? home;
  final Call call;
  @override
  Widget build(BuildContext context) {
    // Subscribe above the navigator, so a platform change also reaches
    // dialogs and pushed viewers without discarding their navigation state.
    MediaQuery.platformBrightnessOf(context);
    return ListenableBuilder(
      listenable: Listenable.merge([display, appearance]),
      builder: (context, _) => CupertinoApp(
        title: '硬传',
        debugShowCheckedModeBanner: false,
        locale: const Locale('zh', 'CN'),
        supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: CupertinoThemeData(
          brightness: darkMode ? Brightness.dark : Brightness.light,
          primaryContrastingColor: onAccent,
          barBackgroundColor: white,
          primaryColor: blue,
          scaffoldBackgroundColor: white,
          textTheme: CupertinoTextThemeData(
            textStyle: style().copyWith(fontFamily: kIsWeb ? 'SyncUI' : null),
          ),
        ),
        builder: (c, child) => DisplaySurface(
          child: AnnotatedRegion<SystemUiOverlayStyle>(
            value: SystemUiOverlayStyle(
              statusBarColor: const Color(0x00000000),
              statusBarIconBrightness: darkMode
                  ? Brightness.light
                  : Brightness.dark,
              statusBarBrightness: darkMode
                  ? Brightness.dark
                  : Brightness.light,
              systemNavigationBarIconBrightness: darkMode
                  ? Brightness.light
                  : Brightness.dark,
              systemNavigationBarColor: white,
              systemNavigationBarContrastEnforced: false,
            ),
            child: ColoredBox(
              color: adaptive(0xffeff4fc, 0xff141d2b),
              child: Column(
                children: [
                  if (kIsWeb)
                    SizedBox(
                      height: 40,
                      child: Row(
                        children: [
                          const SizedBox(width: 16),
                          brand(21),
                          gap,
                          txt('硬传', bold: true, size: 13),
                        ],
                      ),
                    ),
                  Expanded(child: _TerminalSurface(child: child!)),
                ],
              ),
            ),
          ),
        ),
        home: home ?? _Messenger(call: call),
      ),
    );
  }
}

class Workspace extends StatefulWidget {
  const Workspace({super.key, required this.call})
    : _owner = null,
      _visible = true;
  const Workspace._right({
    super.key,
    required this.call,
    required _Workspace owner,
    required bool visible,
  }) : _owner = owner,
       _visible = visible;
  final Call call;
  final _Workspace? _owner;
  final bool _visible;
  @override
  State<Workspace> createState() => _Workspace();
}

class _Workspace extends State<Workspace> {
  // Both panes see the same devices and transfers. Each has its own location,
  // listing, selection, editing controllers and history.
  _Workspace get _host => widget._owner ?? this;
  bool get chatOnly => widget is _Messenger;
  bool get _desktop => isDesktopPlatform(me['platform']);
  bool get _commandPressed => me['platform'] == 'macOS'
      ? HardwareKeyboard.instance.isMetaPressed
      : HardwareKeyboard.instance.isControlPressed;
  bool _hasChatAction(ChatFileAction action) => chatFileActions(
    me['platform'],
    state['chatFileActions'],
  ).contains(action);
  bool get _isRight => widget._owner != null;
  late final _panes = _FilePanes();
  bool _expandSearch = false;
  late final _book = _TabBook(() => ++_host._panes.serial);
  late final _sharedDrag = _DragSession();
  _DragSession get _drag => _host._sharedDrag;
  late final VoidCallback _stopDrops;
  void updateUI(VoidCallback action) {
    if (mounted) setState(action);
  }

  // All lookups in a frame share the same snapshot, including when a search
  // compares every contact name and the preview of its last message.
  J _state = {};
  J get state => _state;
  List<J> devices = const [];
  final _byId = <Object?, J>{};
  final _duplicateNames = <Object?>{};
  J? _localDevice;
  set state(J value) {
    _state = value;
    devices = List<J>.unmodifiable(value['devices'] ?? const []);
    _localDevice = _self(devices);
    _byId.clear();
    _duplicateNames.clear();
    final names = <Object?, Object?>{};
    for (final d in devices) {
      final id = d['id'], name = d['name'];
      _byId.putIfAbsent(id, () => d);
      if (names.putIfAbsent(name, () => id) != id) _duplicateNames.add(name);
    }
  }

  J? _self(List<J> snapshot) =>
      snapshot.where((d) => d['self'] == true).firstOrNull ??
      snapshot.firstOrNull;
  J get me => _localDevice!;

  // Keep the local entry for file operations, but never offer our own
  // identity as a peer, even if another interface advertises the same ID.
  Iterable<J> get remoteDevices {
    final snapshot = devices;
    final localId = _self(snapshot)?['id'];
    return snapshot.where((d) => d['self'] != true && d['id'] != localId);
  }

  List<J> get pairedDevices =>
      remoteDevices.where((d) => d['paired'] == true).toList();
  J? device(dynamic id) => _byId[id];
  List<J> get tasks => List<J>.from(state['tasks'] ?? []);
  final _expandedTransfers = <(String, String)>{};
  final _pendingCancels = <String>{};
  final _pendingSync = <String>{};
  final _chatDrafts = <String, _ChatDraft>{};
  String? _contentOperation;
  List<J>? _chatRows;
  VoidCallback? _closeEmoji;
  int _locationChange = 0;
  (String, String)? _nextLocation;
  bool _libraryActive = false;
  VoidCallback? _cancelMessageSelection;
  List<J> get offers => List<J>.from(state['offers'] ?? []);
  List<J> get recent => List<J>.from(state['recent'] ?? []);
  List<J> get online =>
      remoteDevices.where((d) => d['online'] == true).toList();
  Timer? timer, hide;
  bool _pairing = false;
  bool _handlingShared = false, _shareNeedsPair = false;
  String? _shareNotice;
  final _promptedShares = <String>{};
  VoidCallback? _refreshPairDialog;
  VoidCallback? _handoffDeviceList;
  bool _collapsed = false;
  bool get compactRail =>
      _collapsed || _splitVisible && MediaQuery.sizeOf(context).width < 920;
  final searchFocus = FocusNode();
  bool wide = false, grid = false, reverse = false, selecting = false;
  String sort = 'name', query = '';
  final marked = <String>{};
  final search = TextEditingController();
  void _searchEdited() {
    if (page != 'chat' || _composing(search)) return;
    final next = search.text.trim().toLowerCase();
    if (query != next) setState(() => query = next);
  }

  List<J> files = [];
  J? _clipboard;
  String? _pullingClipboard;
  J? get clip => _host._clipboard;
  set clip(J? value) => _host._clipboard = value;
  String? preferred;
  int revision = 0;
  bool loading = false;
  String? error, notice, failure;
  final history = <Place>[], future = <Place>[];
  Place here = (page: 'devices', device: '', path: '');
  String get page => here.page;
  J get selected => device(here.device) ?? me;
  bool get local => here.device.isEmpty || here.device == me['id'];
  bool get _offlineFolder =>
      page == 'files' && !local && selected['online'] == false;
  String get network => state['bluetooth'] == true
      ? '蓝牙网络'
      : state['wired'] == true
      ? 'USB 有线'
      : state['adapter'] ?? '自动选择';
  static const tabs = {
    'devices': ('我的设备', I.monitorSmartphone),
    'files': ('文件管理', I.folderClosed),
    'chat': ('聊天', I.messagesSquare),
    'recent': ('最近查看', I.history),
    'tasks': ('传输记录', I.arrowDownUp),
  };
  @override
  void initState() {
    super.initState();
    if (_isRight) {
      state = _host.state;
      wide = true;
      _restoreRight();
      return;
    }
    // IMEs can commit a candidate by changing only the composing range.
    search.addListener(_searchEdited);
    _stopDrops = listenDrops(_externalDrop);
    HardwareKeyboard.instance.addHandler(shortcut);
    poll();
    schedulePoll();
    life = AppLifecycleListener(
      onHide: _suspendView,
      onPause: _suspendView,
      onShow: _resumeView,
      onResume: _resumeView,
    );
  }

  @override
  void didUpdateWidget(Workspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_isRight && !oldWidget._visible && widget._visible) {
      _restoreRight();
    }
  }

  AppLifecycleListener? life;
  // Desktop transfers and discovery run in the engine. Keep them alive in
  // the tray but stop querying SQLite and rebuilding the hidden window.
  bool _suspended = false;
  void _suspendView() {
    _suspended = true;
    timer?.cancel();
  }

  void _resumeView() {
    if (!_suspended || !mounted) return;
    _suspended = false;
    schedulePoll();
    poll();
  }

  int previousDelay = 0;
  void schedulePoll() {
    if (_suspended) return;
    final transferring = tasks.any(_isMoving);
    final ms = _pairing && !reduceMotion
        ? 600
        : transferring
        ? (paperMode ? 1900 : 500)
        : paperMode
        ? 5500
        : reduceMotion
        ? 4000
        : 1100;
    if (timer?.isActive == true && previousDelay == ms) return;
    timer?.cancel();
    previousDelay = ms;
    timer = Timer.periodic(Duration(milliseconds: ms), (_) => poll());
  }

  bool shortcut(KeyEvent event) {
    if (!mounted ||
        event is! KeyDownEvent ||
        devices.isEmpty ||
        ModalRoute.of(context)?.isCurrent != true) {
      return false;
    }
    final keyboard = HardwareKeyboard.instance;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape &&
        (_drag.hover.value != null || _drag.payload != null)) {
      _cancelExport();
      return true;
    }
    if (_inExplorer &&
        keyboard.isControlPressed &&
        keyboard.isShiftPressed &&
        key == LogicalKeyboardKey.keyE) {
      _togglePanes();
      return true;
    }
    if (_splitVisible && key == LogicalKeyboardKey.f6) {
      FocusManager.instance.primaryFocus?.unfocus();
      _focusPane(!_panes.rightFocused);
      return true;
    }
    return _focusedPane._paneShortcut(keyboard, key);
  }

  bool _paneShortcut(HardwareKeyboard keyboard, LogicalKeyboardKey key) {
    if (_tabShortcut(keyboard, key)) return true;
    if (key == LogicalKeyboardKey.f5) {
      refresh();
      return true;
    }
    if (key == LogicalKeyboardKey.arrowLeft && keyboard.isAltPressed) {
      back();
      return true;
    }
    if (keyboard.isAltPressed && key == LogicalKeyboardKey.arrowRight) {
      forward();
      return true;
    }
    if (_splitVisible &&
        keyboard.isControlPressed &&
        key == LogicalKeyboardKey.keyF) {
      _focusPaneSearch();
      return true;
    }
    if (keyboard.isControlPressed &&
        key == LogicalKeyboardKey.keyF &&
        searchFocus.context != null) {
      searchFocus.requestFocus();
      search.selection = TextSelection(
        baseOffset: 0,
        extentOffset: search.text.length,
      );
      return true;
    }
    if (key == LogicalKeyboardKey.escape && searchFocus.hasFocus) {
      searchFocus.unfocus();
      search.clear();
      setState(() {
        query = '';
        _expandSearch = false;
      });
      return true;
    }
    if (key == LogicalKeyboardKey.escape && selecting) {
      back();
      return true;
    }
    if (page != 'files' ||
        FocusManager.instance.primaryFocus?.context
                ?.findAncestorWidgetOfExactType<EditableText>() !=
            null) {
      return false;
    }
    final selection = [
      for (final f in files)
        if (marked.contains(f['path']))
          <String, dynamic>{...f, 'device': here.device},
    ];
    if (key == LogicalKeyboardKey.delete && selection.isNotEmpty && writable) {
      removeItems(selection);
      return true;
    }
    if (!keyboard.isControlPressed) return false;
    if (key == LogicalKeyboardKey.keyV && writable) {
      clipboard(here.path);
      return true;
    }
    if (key == LogicalKeyboardKey.keyN && keyboard.isShiftPressed && writable) {
      newFolder();
      return true;
    }
    if (key == LogicalKeyboardKey.keyA) {
      setState(() {
        selecting = true;
        marked.addAll(
          files
              .where((f) => f['name'].toLowerCase().contains(query))
              .map((f) => f['path'] as String),
        );
      });
      return true;
    }
    if (selection.length == 1) {
      if (key == LogicalKeyboardKey.keyC) {
        copy(selection.single);
        return true;
      }
      if (key == LogicalKeyboardKey.keyX && writable) {
        cut(selection.single);
        return true;
      }
    }
    return false;
  }

  Future<void> toggleDisplay(String key, bool value) async {
    final result = await run('display', {key: value});
    if (result != null && mounted && state[key] != value) await poll();
  }

  @override
  void dispose() {
    if (!_isRight) {
      HardwareKeyboard.instance.removeHandler(shortcut);
      _stopDrops();
      _drag.dispose();
    }
    _book.scroll.dispose();
    _thumbnails.clear();
    life?.dispose();
    timer?.cancel();
    hide?.cancel();
    for (final draft in _chatDrafts.values) {
      draft.input.dispose();
    }
    searchFocus.dispose();
    search.dispose();
    super.dispose();
  }

  final _removingDevices = <String>{};
  Set<String> get _removingFrom => _host._removingDevices;
  // Keep a peer's last known directory identity through a temporary outage.
  final _scopes = <String, String>{};
  String? _scopeOf(String owner) => _host._scopes[owner];
  final _thumbnails = _ThumbnailQueue();
  int? _listing;
  String? _cursor;
  int? _readingDelta;
  final _requests = <(Place, String?, String), Future<J>>{};
  bool _refreshAgain = false;

  void _refreshFiles() {
    if (_removingFrom.contains(here.device)) return;
    if (_listing == revision || _readingDelta == revision) {
      _refreshAgain = true;
    } else if (_cursor != null && !_offlineFolder) {
      unawaited(_readDelta());
    } else {
      unawaited(load(silent: true));
    }
  }

  // Both visible panes may be looking at the same snapshot. Only exchange
  // the changes once. A late response must never modify another tab.
  Future<void> _readDelta() async {
    if (!widget._visible ||
        _readingDelta == revision ||
        _removingFrom.contains(here.device)) {
      return;
    }
    final rev = revision;
    final scope = _scopeOf(here.device);
    final key = (here, scope, _cursor!);
    final requests = _host._requests;
    _readingDelta = rev;
    _refreshAgain = false;
    try {
      final response = await requests.putIfAbsent(
        key,
        () => widget
            .call('delta', {
              'device': here.device,
              'path': here.path,
              'shareId': ?scope,
              'cursor': key.$3,
            })
            .whenComplete(() {
              requests.remove(key);
            }),
      );
      if (!mounted ||
          !widget._visible ||
          revision != rev ||
          _offlineFolder ||
          _scopeOf(here.device) != scope ||
          key.$1 != here) {
        return;
      }
      _applyListing(response, scope);
    } catch (e) {
      if (mounted &&
          revision == rev &&
          !_offlineFolder &&
          error != errorText(e)) {
        setState(() => error = errorText(e));
      }
    } finally {
      if (_readingDelta == rev) _readingDelta = null;
      if (mounted && revision == rev && _refreshAgain) _refreshFiles();
    }
  }

  void _applyListing(J result, String? scope) {
    final full = result['entries'] as List?;
    final updates = full ?? result['upserts'] as List;
    final removed = (result['removed'] as List? ?? const []).toSet();
    final cursor = result['cursor'] as String?;
    J scoped(J item) => scope == null ? item : {...item, 'shareId': scope};
    if (full == null && updates.isEmpty && removed.isEmpty) {
      _cursor = cursor;
      if (error != null) setState(() => error = null);
      return;
    }
    final merged = <String, J>{
      if (full == null)
        for (final f in files)
          if (!removed.contains(f['path'])) f['path'] as String: f,
      for (final item in updates) item['path'] as String: scoped(item as J),
    };
    setState(() {
      _cursor = cursor;
      files = merged.values.toList();
      error = null;
      if (marked.isNotEmpty) {
        marked.removeWhere((path) => !merged.containsKey(path));
        if (marked.isEmpty) selecting = false;
      }
    });
  }

  Completer<void>? _pendingPoll;
  Completer<void>? get _polling => _host._pendingPoll;
  bool get busy => _polling != null;
  Future<void> poll() async {
    if (_isRight) return _host.poll();
    if (_contentOperation != null) return;
    if (busy) {
      await _polling?.future;
      return;
    }
    _pendingPoll = Completer<void>();
    try {
      final next = await widget.call('state', {
        if (chatOnly) ...{
          'chatPeer': here.device,
          'messageIds': [
            for (final row in _chatRows ?? const <J>[])
              if (row['kind'] == 'file' && _canCancel(row)) row['id'],
          ],
        },
      });
      if (!mounted) return;
      final completed = tasks
          .where((e) => e['state'] == 'complete')
          .map((e) => e['key'])
          .toSet();
      final old = offers.map((e) => e['offer']).toSet();
      final previous = state;
      final localChanged = state['shareRevision'] != next['shareRevision'];
      final rootChanged =
          state['root'] != null && state['root'] != next['root'];
      final lost = {
        for (final d in devices)
          if (d['paired'] == true) d['id'] as String,
      };
      setState(() {
        state = next;
        failure = null;
      });
      final changed = <String>{};
      for (final d in devices) {
        final id = d['id'] as String;
        if (d['paired'] == false) continue;
        lost.remove(id);
        final scope = d['self'] == true
            ? next['shareId']
            : d['stats']?['shareId'];
        if (scope is String) {
          final last = _scopes[id];
          if (last != null && last != scope) changed.add(id);
          _scopes[id] = scope;
        }
      }
      for (final id in lost) {
        _scopes.remove(id);
        _chatDrafts.remove(id)?.input.dispose();
      }
      if (rootChanged && devices.isNotEmpty) changed.add(me['id']);
      if (lost.isNotEmpty || changed.isNotEmpty) _thumbnails.clear();
      _syncExplorer(previous, changed, lost, localChanged, completed);
      _right?._syncExplorer(previous, changed, lost, localChanged, completed);
      if (_expandedTransfers.isNotEmpty) {
        final groups = {for (final task in tasks) (task['batch'], task['to'])};
        _expandedTransfers.removeWhere((group) => !groups.contains(group));
      }
      _applyDisplay(next);
      schedulePoll();
      _syncTerminal();
      _syncPairDialog();
      if (page == 'chat' && lost.contains(here.device)) {
        go('chat', record: false);
      } else if (here.device.isNotEmpty && device(here.device) == null) {
        go('devices', record: false);
      }
      if (page != 'chat' && offers.any((e) => !old.contains(e['offer']))) {
        info('收到新的文件请求，请在传输记录中查看');
      }
      final shareError = next['sharedError'];
      if (shareError is String &&
          shareError.isNotEmpty &&
          previous['sharedError'] != shareError) {
        _shareNotice = shareError;
      }
      _syncSharedFiles();
    } catch (e) {
      if (mounted) setState(() => failure = errorText(e));
    } finally {
      _pendingPoll?.complete();
      _pendingPoll = null;
    }
  }

  void _syncExplorer(
    J before,
    Set<String> changed,
    Set<String> lost,
    bool localChanged,
    Set<dynamic> completed,
  ) {
    if (_isRight) setState(() => state = _host.state);
    final reset = _discardLocations(changed, lost);
    if (reset || page != 'files' || !widget._visible) return;
    if (_cursor != null && !_offlineFolder) {
      unawaited(_readDelta());
      return;
    }
    final previous = (before['devices'] as List?)
        ?.where((d) => d['id'] == here.device)
        .firstOrNull;
    final peerChanged =
        !local &&
        selected['online'] == true &&
        (previous?['online'] != true ||
            selected['stats']?['shareRevision'] !=
                previous?['stats']?['shareRevision']);
    if ((local && localChanged) ||
        peerChanged ||
        tasks.any(
          (e) =>
              e['state'] == 'complete' &&
              !completed.contains(e['key']) &&
              e['to'] == here.device,
        )) {
      _refreshFiles();
    }
  }

  Future<J?> run(String op, [J args = const {}, String? feedback]) async {
    if (op == 'root' && _removingFrom.contains(me['id'])) {
      info('请等待文件移入回收站后再更换共享目录');
      return null;
    }
    try {
      final result = await widget.call(op, args);
      if (!mounted) return null;
      if (busy) await _polling?.future;
      if (!mounted) return null;
      await poll();
      if (feedback != null) info(feedback);
      return result;
    } catch (e) {
      info(errorText(e));
      return null;
    }
  }

  void info(String text) {
    if (!mounted) return;
    if (_isRight) {
      _host.info(text);
      return;
    }
    hide?.cancel();
    setState(() => notice = text);
    hide = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => notice = null);
    });
  }

  void go(String next, {String? id, String path = '', bool record = true}) {
    if (_isRight && next != 'files') {
      _host.go(next, id: id, path: path, record: record);
      return;
    }
    if (id != null && device(id) == null) {
      info("设备不可用");
      return;
    }
    final target = (page: next, device: id ?? me['id'] as String, path: path);
    if (page == 'chat') _drag.clear();
    if (next == 'files' && desktopFiles) {
      _goFiles(target, record);
      return;
    }
    _rememberFiles();
    if (record && here != target) {
      history.add(here);
      future.clear();
    }
    setState(() {
      here = target;
      files = [];
      query = '';
      search.clear();
      marked.clear();
      selecting = false;
      preferred = null;
      revision++;
      error = null;
    });
    if (next == 'files') load();
  }

  void jump(Place p) => go(
    p.page,
    id: p.device.isEmpty ? null : p.device,
    path: p.path,
    record: false,
  );
  void forward() {
    if (_hasNext) {
      _tabStep(false);
      return;
    }
    if (_splitVisible || future.isEmpty) return;
    history.add(here);
    jump(future.removeLast());
  }

  void back() {
    if (selecting) {
      setState(() {
        selecting = false;
        preferred = null;
        marked.clear();
      });
      return;
    }
    if (_hasPrevious) {
      _tabStep(true);
    } else if (_splitVisible) {
      return;
    } else if (history.isNotEmpty) {
      future.add(here);
      jump(history.removeLast());
    } else if (page != 'devices') {
      go('devices', record: false);
    }
  }

  Future<void> load({bool silent = false, bool force = false}) async {
    final rev = ++revision;
    _cursor = null;
    if (!widget._visible) return;
    // An offline peer's old address can now belong to another device.
    // Wait for a successful heartbeat before listing it again.
    if (_offlineFolder) {
      _listing = null;
      setState(() {
        loading = false;
        error = null;
      });
      return;
    }
    _listing = rev;
    _refreshAgain = false;
    if (!silent) {
      setState(() {
        loading = true;
        error = null;
      });
    }
    try {
      final result = await widget.call('list', {
        'device': here.device,
        'path': here.path,
        'watch': true,
        if (force) 'force': true,
        'shareId': ?_scopeOf(here.device),
      });
      if (!mounted || revision != rev) return;
      _applyListing(result, _scopeOf(here.device));
    } catch (e) {
      if (mounted && revision == rev) setState(() => error = errorText(e));
    } finally {
      if (mounted && revision == rev) {
        _listing = null;
        setState(() => loading = false);
        if (_refreshAgain) _refreshFiles();
      }
    }
  }

  Widget searchBox(String hint) => SizedBox(
    height: wide ? 36 : 44,
    child: CupertinoTextField(
      key: page == 'chat' ? const ValueKey('conversation-search') : null,
      controller: search,
      focusNode: searchFocus,
      keyboardType: TextInputType.text,
      onChanged: page == 'chat'
          ? null
          : (v) => setState(() => query = v.trim().toLowerCase()),
      // The default handler clears the composing range and drops focus
      // before onSubmitted can distinguish an IME action from a search.
      onEditingComplete: page == 'chat'
          ? () {
              if (!_composing(search)) _globalSearch();
            }
          : null,
      textInputAction: page == 'chat' ? TextInputAction.search : null,
      placeholder: hint,
      placeholderStyle: style(13, sub),
      style: style(14),
      decoration: box(r: 8, color: wide ? white : mist),
      padding: const EdgeInsets.symmetric(horizontal: 9),
      prefix: Padding(
        padding: const EdgeInsets.only(left: 12),
        child: Icon(
          page == 'chat' ? I.messagesSquare : I.search,
          color: sub,
          size: 16,
        ),
      ),
      suffix: query.isEmpty
          ? null
          : iconBtn(I.x, '清空', () {
              search.clear();
              setState(() => query = '');
            }, small: wide),
    ),
  );
  String get title => switch (page) {
    'detail' => selected['name'],
    'settings' => '设置',
    'network' => '连接方式',
    'folderSync' => '文件夹同步',
    _ => tabs[page]!.$1,
  };
  Widget navRow(
    String key,
    String name,
    IconData icon, {
    String? deviceId,
    Widget? end,
    VoidCallback? onTap,
  }) {
    final active = key == page && (key != 'detail' || here.device == deviceId);
    final c = active ? blue : ink;
    final activate = onTap ?? () => _navigateRail(key, deviceId);
    if (compactRail) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: hoverTip(
          name,
          DecoratedBox(
            decoration: box(
              r: 10,
              color: active ? pale : const Color(0x00000000),
              border: paperMode && active,
            ),
            child: Hit(
              SizedBox.square(
                dimension: 44,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Icon(icon, color: c, size: 20),
                    if (end != null) Positioned(top: 1, right: 0, child: end),
                  ],
                ),
              ),
              activate,
              hint: name,
            ),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: DecoratedBox(
        decoration: box(
          r: 8,
          color: active
              ? adaptive(0xffdfeeff, 0xff233e61)
              : const Color(0x00000000),
          border: false,
        ),
        child: Hit(
          Container(
            height: 42,
            padding: const EdgeInsets.only(right: 13),
            child: Row(
              children: [
                Container(
                  width: 3,
                  height: 20,
                  decoration: box(
                    color: active
                        ? (paperMode ? ink : blue)
                        : const Color(0x00000000),
                    r: 2,
                    border: false,
                  ),
                ),
                gap,
                Icon(icon, color: c, size: 18),
                gap,
                Expanded(
                  child: txt(name, c: c, bold: active),
                ),
                ?end,
              ],
            ),
          ),
          activate,
        ),
      ),
    );
  }

  List<Widget> _deviceRows() {
    final peers = remoteDevices;
    if (peers.isEmpty) return const [];
    return [
      space,
      line,
      space,
      if (!compactRail)
        Padding(
          padding: const EdgeInsets.only(left: 13, bottom: 12),
          child: txt('设备列表', c: sub, size: 12, bold: true),
        ),
      for (final d in peers.where((d) => d['paired'] == true)) _deviceRail(d),
      for (final d in peers.where((d) => d['paired'] != true)) _deviceRail(d),
    ];
  }

  Widget sidebar() => Container(
    width: compactRail ? 68 : 206,
    padding: const EdgeInsets.fromLTRB(11, 16, 11, 12),
    decoration: BoxDecoration(
      color: sheetTone,
      border: Border(right: BorderSide(color: edge)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!kIsWeb && !compactRail) ...[
          Row(
            children: [
              gap,
              brand(30),
              gap,
              Expanded(child: txt('硬传', bold: true, size: 19)),
            ],
          ),
          space,
        ],
        Expanded(
          child: ListView(
            children: [
              for (final e in tabs.entries)
                navRow(e.key, e.value.$1, e.value.$2, end: _tabBadge(e.key)),
              navRow(
                'folderSync',
                '文件夹同步',
                I.folderSync,
                end: badge(_conflictCount),
              ),
              if (_inExplorer) _localFolderRail(),
              ..._deviceRows(),
            ],
          ),
        ),
        navRow('network', network, I.radio),
        navRow('settings', '设置', I.settings2),
      ],
    ),
  );
  Widget? _tabBadge(String tab) => switch (tab) {
    'tasks' => badge(offers.length),
    'chat' => badge(_unreadCount),
    _ => null,
  };

  Widget? badge(int count) => count < 1
      ? null
      : Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
          decoration: box(color: paperMode ? ink : actionFill, border: false),
          child: txt(
            count > 99 ? '99+' : '$count',
            c: onAccent,
            size: 11,
            bold: true,
          ),
        );
  Widget bottomBar() => Container(
    constraints: const BoxConstraints(minHeight: 68),
    padding: const EdgeInsets.symmetric(vertical: 5),
    decoration: BoxDecoration(
      color: white,
      border: Border(top: BorderSide(color: edge)),
    ),
    child: Row(
      children: [
        for (final e in tabs.entries)
          Expanded(
            child: Builder(
              builder: (context) {
                final active =
                    page == e.key || page == 'detail' && e.key == 'devices';
                final c = active ? blue : sub;
                return Hit(
                  Container(
                    constraints: const BoxConstraints(minHeight: 52),
                    alignment: Alignment.center,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Stack(
                          clipBehavior: Clip.none,
                          children: [
                            Container(
                              width: 48,
                              height: 30,
                              decoration: box(
                                color: active ? pale : const Color(0x00000000),
                                r: 12,
                                border: paperMode && active,
                              ),
                              child: Icon(e.value.$2, color: c, size: 21),
                            ),
                            if (_tabBadge(e.key) case final counter?)
                              Positioned(top: -3, right: -4, child: counter),
                          ],
                        ),
                        const SizedBox(height: 2),
                        txt(e.value.$1, c: c, size: 12, bold: active),
                      ],
                    ),
                  ),
                  () => go(e.key),
                );
              },
            ),
          ),
      ],
    ),
  );
  Widget desktopBar() => Container(
    height: 58,
    padding: const EdgeInsets.symmetric(horizontal: 14),
    decoration: BoxDecoration(
      color: sheetTone,
      border: Border(bottom: BorderSide(color: edge)),
    ),
    child: Row(
      children: [
        iconBtn(
          I.panelLeft,
          compactRail ? '展开导航栏' : '收起导航栏',
          () => setState(() => _collapsed = !_collapsed),
          small: true,
        ),
        iconBtn(
          I.arrowLeft,
          '后退  Alt + ←',
          history.isEmpty && !_hasPrevious ? null : back,
          small: true,
        ),
        iconBtn(
          I.arrowRight,
          '前进  Alt + →',
          future.isEmpty && !_hasNext ? null : forward,
          small: true,
        ),
        iconBtn(I.refreshCw, '刷新  F5', refresh, small: true),
        gap,
        Expanded(
          child: Container(
            height: 36,
            decoration: box(r: 8, color: canvasTone),
            child: page == 'files'
                ? fileBreadcrumbs()
                : Row(
                    children: [
                      iconBtn(
                        I.house,
                        '返回我的设备',
                        () => go('devices'),
                        small: true,
                        c: blue,
                      ),
                      Icon(I.chevronRight, size: 14, color: sub),
                      gap,
                      Expanded(child: txt(title, size: 13)),
                    ],
                  ),
          ),
        ),
        if (tabs.containsKey(page) && page != 'tasks') ...[
          gap,
          SizedBox(
            width: MediaQuery.sizeOf(context).width < 920 ? 156 : 224,
            child: searchBox(switch (page) {
              'files' => '搜索当前文件夹',
              'recent' => '搜索最近查看',
              'chat' => '搜索会话',
              _ => '搜索设备和文件',
            }),
          ),
        ],
      ],
    ),
  );
  void refresh() {
    if (_offlineFolder) {
      run('refresh', {'device': here.device});
    } else if (page == 'files') {
      load(force: true);
    } else {
      run('refresh', {}, '已刷新设备列表');
    }
  }

  Widget header() => Padding(
    padding: EdgeInsets.only(bottom: wide ? 18 : 12),
    child: Row(
      children: [
        if (!wide && page != 'devices') iconBtn(I.chevronLeft, '返回', back),
        Expanded(
          child: txt(
            page == 'detail' ? '设备详情' : title,
            bold: true,
            size: wide ? 25 : 23,
          ),
        ),
        if (page == 'devices') ...[
          if (!wide) iconBtn(I.settings, '设置', () => go('settings')),
          if (!wide) const SizedBox(width: 4),
          button(I.plus, '添加设备', addDevice, primary: true, compact: wide),
        ] else if (page == 'chat')
          iconBtn(I.circlePlus, '添加设备', addDevice, c: blue)
        else if (page == 'folderSync')
          button(I.plus, '新建同步', () => _newSync(), primary: true, compact: wide)
        else if (page == 'recent' || page == 'tasks') ...[
          if (page == 'tasks' && !wide)
            Stack(
              children: [
                iconBtn(I.folderSync, '文件夹同步', () => go('folderSync'), c: blue),
                if (badge(_conflictCount) case final counter?)
                  Positioned(
                    right: 0,
                    top: 0,
                    child: IgnorePointer(child: counter),
                  ),
              ],
            ),
          iconBtn(I.trash2, '清空记录', () async {
            if (await confirm('清空记录', '仅清空本机的历史记录，已保存的文件会保留。')) {
              run(page == 'recent' ? 'clearRecent' : 'clearTasks');
            }
          }),
        ] else if (page == 'files') ...[
          iconBtn(
            grid ? I.list : I.layoutGrid,
            '切换视图',
            () => setState(() => grid = !grid),
          ),
          iconBtn(I.ellipsis, '文件夹操作', folderActions),
        ] else if (!wide)
          iconBtn(I.refreshCw, '刷新', refresh),
      ],
    ),
  );
  @override
  Widget build(BuildContext context) {
    MediaQuery.platformBrightnessOf(context);
    if (_isRight) {
      return widget._visible ? _splitPane() : const SizedBox.shrink();
    }
    if (devices.isEmpty) {
      return CupertinoPageScaffold(
        child: Center(
          child: failure == null
              ? const CupertinoActivityIndicator()
              : button(I.refreshCw, '重试', poll),
        ),
      );
    }
    wide = MediaQuery.sizeOf(context).width >= 760;
    // A narrow layout (e.g. after rotating a tablet) navigates without tabs.
    if (_inExplorer && _book.current?.place != here) {
      _book.current =
          _book.opened.where((t) => t.place == here).firstOrNull ??
          _book.create(here);
    }
    final pad = wide
        ? (MediaQuery.sizeOf(context).width < 920 ? 18.0 : 26.0)
        : 16.0;
    final content = switch (page) {
      'devices' => home(),
      'detail' => details(),
      'network' => connections(),
      'settings' => settings(),
      'folderSync' => _syncPage(),
      'tasks' => transfers(),
      'chat' => chat(),
      'recent' => recents(),
      _ => explorer(),
    };
    final inThread = page == 'chat' && !local;
    final showTabs = !wide && tabs.containsKey(page) && !inThread;
    final chatPanel = page == 'chat' && (wide || inThread);
    return PopScope(
      canPop: history.isEmpty && !selecting,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) back();
      },
      child: CupertinoPageScaffold(
        backgroundColor:
            const {
              'devices',
              'settings',
              'network',
              'detail',
              'folderSync',
            }.contains(page)
            ? canvasTone
            : white,
        child: SafeArea(
          child: DefaultTextStyle(
            style: style().copyWith(fontFamily: kIsWeb ? 'SyncUI' : null),
            child: Stack(
              children: [
                Row(
                  children: [
                    if (wide) sidebar(),
                    Expanded(
                      child: _paneLayout(
                        () => Column(
                          children: [
                            if (_inExplorer) _tabStrip(),
                            if (wide) desktopBar(),
                            Expanded(
                              child: Padding(
                                padding: chatPanel
                                    ? EdgeInsets.zero
                                    : EdgeInsets.fromLTRB(
                                        pad,
                                        _inExplorer
                                            ? 14
                                            : wide
                                            ? 23
                                            : 10,
                                        pad,
                                        0,
                                      ),
                                child: Column(
                                  children: [
                                    if (!chatPanel && !_inExplorer) header(),
                                    if (offers.isNotEmpty &&
                                        page != 'tasks' &&
                                        page != 'chat')
                                      Padding(
                                        padding: const EdgeInsets.only(
                                          bottom: 10,
                                        ),
                                        child: DecoratedBox(
                                          decoration: box(
                                            color: pale,
                                            border: false,
                                          ),
                                          child: tile(
                                            I.inbox,
                                            '${offers.length} 个文件待接收',
                                            null,
                                            () => go('tasks'),
                                          ),
                                        ),
                                      ),
                                    Expanded(child: content),
                                  ],
                                ),
                              ),
                            ),
                            if (showTabs) bottomBar(),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
                if (_inExplorer) _dropBanner(),
                if (notice != null && _drag.hover.value == null)
                  Positioned(
                    left: 22,
                    right: 22,
                    bottom:
                        (showTabs ? 80.0 : 24.0) +
                        (page == 'files' || inThread ? 56.0 : 0.0),
                    child: Center(
                      child: Hit(
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 13,
                          ),
                          decoration: box(color: ink, border: false),
                          child: txt(
                            notice!,
                            c: paperMode ? onAccent : white,
                            lines: 3,
                          ),
                        ),
                        () => setState(() => notice = null),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
