part of 'desk.dart';

// Only the local RPC can open a session. The native renderer receives a
// resolved path from an existing preview ticket, never a caller-supplied path.
class _ViewerSession {
  _ViewerSession(this.request, this.kind);
  final String kind;
  bool get cad => kind == 'cad';
  String get label => cad ? 'CAD' : 'PDF';
  bool supports(String path) => (cad ? const {'.dxf', '.dwg'} : const {'.pdf'})
      .contains(p.extension(path).toLowerCase());
  final String? request;
  final id = randomKey();
  int pages = 0;
  int received = 0, total = 0;
  bool started = false;
  File? temporary;
  StreamIterator<List<int>>? download;
}

extension _ViewerSessions on Desk {
  Future<void> _initViewerCache(String? thumbRoot) async {
    final privateRoot = platform == 'Windows' ? thumbRoot : null;
    _viewerCache = privateRoot ?? Directory.systemTemp.path;
    if (testing) return;
    for (final kind in ['Pdf', 'Cad']) {
      await _clearAbandoned(Directory(p.join(_viewerCache, 'SyncDesk$kind')));
    }
  }

  Future<void> _clearAbandoned(Directory folder) async {
    // Remove private partial copies left by a killed process.
    try {
      if (await FileSystemEntity.isLink(folder.path) ||
          !await folder.exists()) {
        return;
      }
      final pattern = RegExp(r'^syncdesk-[0-9a-f]{64}\.(pdf|dxf|dwg)$');
      await for (final file in folder.list(followLinks: false)) {
        if (file is File && pattern.hasMatch(p.basename(file.path))) {
          await _deleteStagedFile(file);
        }
      }
    } on FileSystemException {
      // Cache availability must not block startup.
    }
  }

  Future<void> _deleteStagedFile(File? file) async {
    if (file == null) return;
    try {
      await file.delete();
    } on FileSystemException {
      // Already removed, or the renderer still holds the file until it exits.
    }
  }

  void _checkViewer(_ViewerSession session) {
    if (!identical(_viewerSession, session) || _stopping) {
      throw FormatException('${session.label} 已关闭');
    }
  }

  Future<void> _closeViewer(_ViewerSession session) async {
    if (identical(_viewerSession, session)) _viewerSession = null;
    session.download?.cancel().ignore();
    if (session.started) {
      try {
        await native('${session.kind}Close', {'session': session.id});
      } catch (_) {
        // The host also closes its renderer on exit.
      }
    }
    await _deleteStagedFile(session.temporary);
  }

  Future<File> _stageViewerFile(
    _ViewerSession session,
    String peer,
    String path,
    String? scope,
  ) async {
    // Both renderers require seekable input. Stream one private copy to disk.
    const limit = 512 << 20;
    final response = await request(
      peer,
      'file',
      path: path,
      headers: {'x-sync-share': ?scope},
    );
    final stream = session.download = StreamIterator<List<int>>(response);
    try {
      _checkViewer(session);
      final length = response.contentLength;
      if (response.statusCode != HttpStatus.ok || length < 1) {
        throw const FormatException('无法读取远端文件，文件可能为空或已更改');
      }
      if (length > limit) {
        throw const FormatException('远端文件超过 512 MiB，请先下载到本机再打开');
      }
      session.total = length;
      final folder = Directory(
        p.join(_viewerCache, session.cad ? 'SyncDeskCad' : 'SyncDeskPdf'),
      );
      if (await FileSystemEntity.isLink(folder.path)) {
        throw const FormatException('预览临时目录不可用');
      }
      final dir = await folder.create(recursive: true);
      final cache = await dir.resolveSymbolicLinks();
      final shared = await share.root.resolveSymbolicLinks();
      if (p.equals(shared, cache) || p.isWithin(shared, cache)) {
        throw const FormatException('预览临时目录不能位于共享目录中');
      }
      _checkViewer(session);
      final file = File(
        p.join(
          cache,
          'syncdesk-${session.id}${p.extension(path).toLowerCase()}',
        ),
      );
      await file.create(exclusive: true);
      session.temporary = file;
      _checkViewer(session);
      final target = await file.open(mode: FileMode.writeOnly);
      try {
        int received = 0;
        while (await stream.moveNext().timeout(const Duration(seconds: 30))) {
          _checkViewer(session);
          final chunk = stream.current;
          received += chunk.length;
          if (received > length) throw const FormatException('文件大小已更改');
          await target.writeFrom(chunk);
          session.received = received;
        }
        _checkViewer(session);
        if (received != length) throw const FormatException('文件传输中断，请重试');
      } finally {
        await target.close();
      }
      return file;
    } finally {
      session.download = null;
      await stream.cancel();
    }
  }

  Future<File> _viewerSource(_ViewerSession session, dynamic url) async {
    final invalid = FormatException('文件预览链接已失效，请重新打开');
    if (url is! String || !url.startsWith('$origin/')) throw invalid;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.hasQuery || uri.hasFragment) throw invalid;
    final parts = uri.pathSegments;
    if (parts.length == 2 && parts.first == 'attachment') {
      final item = _chatLinks[parts.last];
      if (item == null) throw invalid;
      final file = await _chatPreviewFile(item.$1, item.$2);
      if (!session.supports(file.path)) throw invalid;
      return file;
    }
    if (parts.length != 3 || parts.first != 'file') throw invalid;
    final item = _links[parts[1]];
    if (item == null ||
        parts.last != item.$2.split('/').last ||
        !session.supports(item.$2)) {
      throw invalid;
    }
    final (peer, path, scope) = item;
    _checkScope(scope, peer);
    if (peer == id) return File(await share.resolve(path));
    late File result;
    await _duringTransfer(() async {
      result = await _stageViewerFile(session, peer, path, scope);
    });
    return result;
  }

  Future<Json> _viewerRpc(String op, Json args) async {
    final current = _viewerSession;
    if (op == 'viewerProgress') {
      if (current == null ||
          current.request == null ||
          current.request != args['request'] ||
          current.total <= 0) {
        return {};
      }
      return {'received': current.received, 'total': current.total};
    }
    final kind = op.startsWith('cad') ? 'cad' : 'pdf';
    if (op == '${kind}Close') {
      if (current != null &&
          current.kind == kind &&
          (current.id == args['session'] ||
              (args['session'] == null &&
                  current.request != null &&
                  current.request == args['request']))) {
        await _closeViewer(current);
      }
      return {};
    }
    if (op == 'cadTile') {
      if (current == null ||
          !current.cad ||
          !current.started ||
          args['session'] != current.id) {
        throw const FormatException('请重新打开图纸');
      }
      final level = args['level'], x = args['x'], y = args['y'];
      if (level is! int ||
          level < 0 ||
          level > 23 ||
          x is! int ||
          y is! int ||
          x < 0 ||
          y < 0 ||
          x >= (1 << level) ||
          y >= (1 << level)) {
        throw const FormatException('图块坐标无效');
      }
      final tile = await native('cadTile', {
        'session': current.id,
        'level': level,
        'x': x,
        'y': y,
      });
      _checkViewer(current);
      return tile == null ? {} : Json.from(tile);
    }
    if (op == 'pdfPage') {
      if (current == null || current.cad || args['session'] != current.id) {
        throw const FormatException('请重新打开 PDF');
      }
      final page = args['page'], width = args['width'];
      if (page is! int ||
          page < 0 ||
          page >= current.pages ||
          width is! int ||
          width < 240 ||
          width > 3000) {
        throw const FormatException('PDF 页码或尺寸无效');
      }
      final data = await native('pdfPage', {
        'session': current.id,
        'page': page,
        'width': width,
      });
      _checkViewer(current);
      return Json.from(data);
    }
    final request = args['request'];
    if (request != null &&
        (request is! String || request.isEmpty || request.length > 64)) {
      throw const FormatException('预览请求无效');
    }
    final session = _viewerSession = _ViewerSession(request, kind);
    try {
      if (current != null) await _closeViewer(current);
      _checkViewer(session);
      final file = await _viewerSource(session, args['url']);
      if (!await file.exists() || (await file.length()) == 0) {
        throw FormatException('${session.label} 为空或已移动，请重新选择');
      }
      _checkViewer(session);
      session.started = true;
      final opened = await native('${kind}Open', {
        'session': session.id,
        'path': file.path,
      });
      _checkViewer(session);
      if (session.cad) {
        final result = <String, dynamic>{'session': session.id};
        for (final field in [
          'widthRatio',
          'heightRatio',
          'centerX',
          'centerY',
        ]) {
          final value =
              opened?[field] ?? (field.startsWith('center') ? .5 : null);
          if (value is! num ||
              !value.isFinite ||
              value < 0 ||
              value > 1.000001) {
            throw const FormatException('图纸范围无效');
          }
          result[field] = value;
        }
        return result;
      }
      final pages = opened?['pages'];
      if (pages is! int || pages < 1) {
        throw const FormatException('PDF 没有可读取的页面');
      }
      session.pages = pages;
      return {'session': session.id, 'pages': pages};
    } catch (_) {
      await _closeViewer(session);
      rethrow;
    }
  }
}
