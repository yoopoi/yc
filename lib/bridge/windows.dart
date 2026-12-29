import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../engine/mesh.dart' show validId;
import '../engine/storage.dart';
import 'drop_stub.dart' show claimDesktopDrop;
import 'windows_helpers.dart';
import 'windows_store.dart';

/// Local host operations only. The network API never exposes this channel.
final class WindowsBridge {
  WindowsBridge({WindowsStore? store}) : _store = store ?? WindowsStore();

  static const _channel = MethodChannel('syncdesk/native');
  final WindowsStore _store;
  late final _helpers = WindowsHelpers(_store.directory);
  // The engine owns migration and persistence. This is the active attachment
  // boundary only; info must continue to report the original profile path.
  late String _chatRoot = p.join(_store.directory.path, 'Chats');

  static final _openable =
      ('txt md csv pdf doc docx xls xlsx ppt pptx odt ods odp rtf dwg dxf '
              'png jpg jpeg jfif heic heif hif avif bmp gif webp ico tif tiff apng '
              'dng raw nef nrw cr2 cr3 crw arw srf sr2 raf rw2 rwl orf pef srw '
              '3fr fff dcr kdc erf mrw iiq x3f '
              'mp4 m4v webm mov mkv avi mpeg mpg 3gp 3gpp mp3 aac m4a wav ogg opus flac wmv m2ts')
          .split(' ')
          .toSet();

  Future<List<String>> _select(String op) async =>
      await _channel.invokeListMethod<String>(op) ?? const [];

  Future<String?> _pickContentRoot() async {
    final choice = (await _select('chooseFolder')).firstOrNull;
    if (choice == null) return null;
    if ((await DropSource(choice).describe())['dir'] != true) {
      throw const FormatException('请选择本地文件夹');
    }
    // File attributes alone do not tell us whether a Windows ACL permits
    // creating files. Probe with an exclusive name, never touch user content.
    final probe = File(p.join(choice, '.syncdesk-check-${randomKey()}.tmp'));
    try {
      await probe.create(exclusive: true);
      await probe.delete();
    } on FileSystemException {
      throw const FormatException('无法写入所选目录，请检查权限');
    }
    return choice;
  }

  Future<void> _setContentRoot(Object? path) async {
    if (path is! String ||
        !p.equals(p.basename(path), 'Chats') ||
        (await DropSource(path).describe())['dir'] != true) {
      throw const FormatException('聊天存储目录不可用');
    }
    _chatRoot = path;
  }

  // The existing native channel uses ShellExecuteW with a fixed verb and no
  // parameters. Hand it a parsed web URI only, never an arbitrary protocol.
  String _webLink(Object? value) {
    const invalid = FormatException('只允许打开不含账号密码的 HTTP 或 HTTPS 网页');
    if (value is! String ||
        value.length > 8192 ||
        RegExp(
          r'[\s\x00-\x1f\x7f-\x9f\\"<>\u202a-\u202e\u2066-\u2069]',
        ).hasMatch(value) ||
        RegExp(
          r'%(?![a-f0-9]{2})|%(?:0[0-9a-f]|1[0-9a-f]|7f)',
          caseSensitive: false,
        ).hasMatch(value)) {
      throw invalid;
    }
    final authority = RegExp(
      r'^https?://([^/?#]+)',
      caseSensitive: false,
    ).firstMatch(value)?.group(1);
    final uri = Uri.tryParse(value);
    if (authority == null ||
        authority.contains(RegExp(r'[@%]')) ||
        authority.endsWith(':') ||
        uri == null ||
        !uri.hasAuthority ||
        uri.userInfo.isNotEmpty ||
        uri.host.isEmpty ||
        uri.port < 1 ||
        uri.port > 65535) {
      throw invalid;
    }
    final host = uri.host;
    if (InternetAddress.tryParse(host) == null) {
      final labels = host.endsWith('.')
          ? host.substring(0, host.length - 1)
          : host;
      final label = RegExp(r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$');
      if (labels.length > 253 || !labels.split('.').every(label.hasMatch)) {
        throw invalid;
      }
    }
    return uri.toString();
  }

  Future<String> _checkedChatFile(Object? path) async {
    final files = p.join(_chatRoot, 'Files');
    const invalid = FormatException('请选择已保存的聊天附件');
    if (path is! String || !p.isAbsolute(path) || !p.isWithin(files, path)) {
      throw invalid;
    }
    final segments = p.split(p.relative(path, from: files));
    if (segments.length != 3 ||
        !validId(segments[0]) ||
        !validId(segments[1])) {
      throw invalid;
    }
    final file = DropSource(path);
    if ((await file.describe())['dir'] == true) throw invalid;
    return file.source;
  }

  bool _dragging = false;
  bool _capturing = false;

  bool _isChatImport(String directory) {
    final inbox = p.join(_chatRoot, 'Files', 'Import');
    return p.isAbsolute(directory) &&
        p.equals(p.dirname(directory), inbox) &&
        validId(p.basename(directory));
  }

  Future<int> _chatImage(Object? directory, {int? sequence}) async {
    final capture = sequence == null;
    if (capture && _capturing) return 0;
    const invalid = FormatException('无法访问图片暂存目录');
    if (directory is! String || !_isChatImport(directory)) {
      throw invalid;
    }
    if (capture) _capturing = true;
    try {
      // The user can keep the selection open indefinitely. Recheck the entire
      // path for links and reparse points before publishing the attachment.
      final target = DropSource(directory);
      if ((await target.describe())['dir'] != true) throw invalid;
      final png = capture
          ? await _channel.invokeMethod<Uint8List>('captureChat')
          : await _helpers.chatImage(sequence);
      if (png == null || png.isEmpty) return 0;
      if ((await target.describe())['dir'] != true ||
          !_isChatImport(directory)) {
        throw invalid;
      }
      final label = capture ? '截图' : '粘贴图片';
      await Share(Directory(directory)).write(
        '$label-${DateTime.now().millisecondsSinceEpoch}.png',
        Stream.value(png),
        png.length,
      );
      return 1;
    } finally {
      if (capture) _capturing = false;
    }
  }

  Future<bool> _dragChatFiles(Object? paths) async {
    if (_dragging) return false;
    if (paths is! List || paths.isEmpty || paths.length > 512) {
      throw const FormatException('一次只能拖出 1 到 512 个聊天附件');
    }
    _dragging = true;
    try {
      final input = List<Object?>.of(paths);
      final seen = <String>{};
      final files = <String>[];
      // Preserve distinct attachments with the same filename. Explorer owns
      // the destination and its conflict dialog. No staging or source rename.
      for (var i = 0; i < input.length; i += 16) {
        final batch = await Future.wait(
          input.skip(i).take(16).map(_checkedChatFile),
        );
        for (final file in batch) {
          if (seen.add(file.toLowerCase())) files.add(file);
        }
      }
      return await _channel.invokeMethod<bool>('dragChatFiles', files) ?? false;
    } finally {
      _dragging = false;
    }
  }

  Future<int> _import(String directory, String action) async {
    final chat = p.isWithin(_chatRoot, directory);
    final chatPaste = action == 'paste' && _isChatImport(directory);
    final selection = await _channel.invokeMethod<Object>(
      action,
      chatPaste ? 'chat' : null,
    );
    if (chatPaste && selection is int) {
      return _chatImage(directory, sequence: selection);
    }
    final paths = (selection as List?)?.cast<String>() ?? const <String>[];
    if (paths.isEmpty) return 0;
    if (chat && !p.isWithin(_chatRoot, directory)) {
      throw const FormatException('聊天存储目录已变更，请重试');
    }
    if (chat && paths.length > 40) {
      throw const FormatException('一次最多发送 40 个文件');
    }
    final destination = Share(Directory(directory));
    int count = 0;
    for (final source in paths) {
      final file = DropSource(source);
      final item = await file.describe();
      if (item['dir'] == true) {
        if (action == 'paste') continue;
        throw const FormatException('请先压缩文件夹再发送');
      }
      final extension = p.extension(file.name);
      final stem = p.basenameWithoutExtension(file.name);
      var name = file.name;
      for (int index = 2; ; index++) {
        final path = await destination.resolve(name);
        if (await FileSystemEntity.type(path, followLinks: false) ==
            FileSystemEntityType.notFound) {
          break;
        }
        final suffix = ' ($index)$extension';
        if (index > 10000 || suffix.length >= 245) {
          throw const FormatException('同名文件过多或名称过长');
        }
        final limit = 245 - suffix.length;
        name = checkedName(
          '${stem.length > limit ? stem.substring(0, limit) : stem}$suffix',
        );
      }
      // Stream to an exclusive temporary file. A cancelled or failed import
      // cannot publish a partially written attachment or replace another file.
      final input = File(await file.resolve(file.name));
      await destination.write(name, input.openRead(), item['size']);
      count++;
    }
    return count;
  }

  Future<dynamic> call(String op, Json args) async {
    switch (op) {
      case 'info':
        final downloads = await _channel.invokeMethod<String>('downloads');
        if (downloads == null || !p.isAbsolute(downloads)) {
          throw const FormatException('无法找到 Windows 下载目录');
        }
        final base = _store.directory.path;
        return {
          'platform': 'Windows',
          'chatFileActions': ['drop', 'dragOut', 'reveal'],
          'name': Platform.localHostname,
          'root': p.join(downloads, 'SyncDesk'),
          'chatRoot': p.join(base, 'Chats'),
          'thumbRoot': p.join(base, 'Thumbnails'),
          'syncRoot': p.join(base, 'FolderSync'),
        };
      case 'save':
        await _store.save(args['data']);
        return null;
      case 'load':
        return _store.load();
      case 'stats':
        final values = await _channel.invokeMapMethod<String, dynamic>(
          'stats',
          args['root'],
        );
        return {...?values, 'os': Platform.operatingSystemVersion};
      case 'interfaces':
      case 'bluetooth':
      case 'usb':
      case 'bluetoothSettings':
        return _channel.invokeMethod(op);
      case 'appearance':
        return _channel.invokeMethod(
          op,
          args['eink'] == true ? 'light' : args['theme'],
        );
      case 'claimDrop':
        return claimDesktopDrop(args['token']);
      case 'pickContentRoot':
        return _pickContentRoot();
      case 'setContentRoot':
        await _setContentRoot(args['path']);
        return null;
      case 'pickRoot':
        final choice = (await _select('chooseFolder')).firstOrNull;
        if (choice == null) return null;
        if ((await DropSource(choice).describe())['dir'] != true) {
          throw const FormatException('请选择本地文件夹');
        }
        return choice;
      case 'import':
      case 'paste':
        return _import(args['dir'], op == 'paste' ? 'paste' : 'chooseFiles');
      case 'captureChat':
        return _chatImage(args['dir']);
      case 'openWebLink':
        return _channel.invokeMethod<void>('open', _webLink(args['url']));
      case 'revealChatFile':
        // Selection uses SHOpenFolderAndSelectItems, never the file's verb.
        return _channel.invokeMethod<void>(
          'reveal',
          await _checkedChatFile(args['path']),
        );
      case 'dragChatFiles':
        return _dragChatFiles(args['paths']);
      case 'open':
      case 'reveal':
      case 'copy':
        final file = DropSource(args['path']);
        final info = await file.describe();
        if (op != 'reveal' && info['dir'] == true) {
          throw const FormatException('请选择本地文件');
        }
        if (op == 'open' &&
            !_openable.contains(
              p.extension(file.name).toLowerCase().replaceFirst('.', ''),
            )) {
          throw const FormatException('仅允许通过系统应用打开常用文档和媒体文件');
        }
        return _channel.invokeMethod(op, file.source);
      case 'clipboardRead':
      case 'clipboardWrite':
        return _helpers.clipboard(op == 'clipboardWrite' ? args : null);
      case 'thumbnail':
        if (args['metadata'] == true) {
          return _helpers.thumbnailInfo(args['path'], args['size'] ?? 160);
        }
        return _helpers.thumbnail(args['path'], args['size'] ?? 160);
      case 'pdfOpen':
      case 'pdfPage':
      case 'pdfClose':
      case 'cadOpen':
      case 'cadTile':
      case 'cadClose':
        return _helpers.viewer(op, args);
      default:
        throw const FormatException('不支持的本机操作');
    }
  }

  Future<void> close() => _helpers.close();
}
