part of 'storage.dart';

// FileSystemEntity.type(..., followLinks: false) alone does not identify every
// Windows reparse tag. A link may have been added since a task was queued.
final _kernel32 = DynamicLibrary.open('kernel32.dll');
final _driveType = _kernel32
    .lookupFunction<
      Uint32 Function(Pointer<Utf16>),
      int Function(Pointer<Utf16>)
    >('GetDriveTypeW');
final _attributes = _kernel32
    .lookupFunction<
      Uint32 Function(Pointer<Utf16>),
      int Function(Pointer<Utf16>)
    >('GetFileAttributesW');

void _checkDropEntry(String path) {
  if (!Platform.isWindows) return;
  final flags = using(
    (arena) => _attributes((r'\\?\' + path).toNativeUtf16(allocator: arena)),
  );
  if (flags == 0xffffffff) throw const FormatException('拖入的项目已移动或无法读取');
  if ((flags & 0x400) != 0) throw const FormatException('拖入的项目包含链接或重解析点');
}

/// A private, task-local reader. Its parent is never used as Desk.share and
/// even another file in that parent cannot be read through this instance.
final class DropSource extends Share {
  DropSource(this.source) : super(Directory(p.dirname(source))) {
    if (!p.isAbsolute(source) ||
        p.normalize(source) != source ||
        Platform.isWindows && !RegExp(r'^[a-zA-Z]:\\').hasMatch(source) ||
        p.rootPrefix(source) == source) {
      throw const FormatException('请选择本地文件或文件夹');
    }
    // Check again on every attempt. A drive letter may have been remapped
    // between the Explorer gesture and resuming after a restart.
    if (Platform.isWindows) {
      final kind = using(
        (arena) =>
            _driveType(p.rootPrefix(source).toNativeUtf16(allocator: arena)),
      );
      // Removable, fixed, CD-ROM, RAM disk. Exclude remote and unknown.
      if (!const {2, 3, 5, 6}.contains(kind)) {
        throw const FormatException('请选择本地磁盘中的文件或文件夹');
      }
    }
    for (final segment in p.split(source).skip(1)) {
      checkedName(segment);
    }
  }
  final String source;
  String get name => p.basename(source);

  @override
  Future<String> resolve(String relative, {bool allowRoot = false}) async {
    if (relative != name && !relative.startsWith('$name/')) {
      throw const FormatException('超出拖入范围');
    }
    if (Platform.isWindows) {
      var path = p.rootPrefix(source);
      for (final part in [
        ...p.split(root.path).skip(1),
        ...relative.split('/'),
      ]) {
        path = p.join(path, checkedName(part));
        _checkDropEntry(path);
      }
    }
    if (!p.equals(root.path, await root.resolveSymbolicLinks())) {
      throw const FormatException('拖入的来源路径已改变');
    }
    final path = await super.resolve(relative);
    if (!p.equals(path, source) && !p.isWithin(source, path)) {
      throw const FormatException('超出拖入范围');
    }
    return path;
  }

  @override
  Future<List<Json>> list(String dir) => _list(dir, strict: true);

  Future<Json> describe() async {
    final path = await resolve(name);
    final stat = await FileStat.stat(path);
    final folder = stat.type == FileSystemEntityType.directory;
    if (!folder && stat.type != FileSystemEntityType.file) {
      throw const FormatException('请选择本地文件或文件夹');
    }
    return {
      'name': name,
      'path': name,
      'size': folder ? 0 : stat.size,
      'time': stat.modified.millisecondsSinceEpoch,
      'dir': folder,
    };
  }
}
