import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'storage.dart' show Json;

/// Private, expendable LRU. The database stores small renditions, never shared
/// paths, local filenames or downloaded-file records.
class ThumbnailStore {
  ThumbnailStore({this.capacity = 64 << 20, this.limit = 2048});
  final int capacity, limit;
  Database? _db;
  String? _root;
  int bytes = 0;
  int count = 0;
  int _serial = 0;
  int generation = 0;

  Future<void> open(String? path, Directory share) async {
    if (path == null) return;
    try {
      if (await FileSystemEntity.isLink(path)) return;
      final dir = await Directory(path).create(recursive: true);
      _root = await dir.resolveSymbolicLinks();
      if (await share.exists()) await checkRoot(share);
      final file = p.join(_root!, 'thumbnails.sqlite');
      if ([
        '',
        '-wal',
        '-shm',
        '-journal',
      ].any((suffix) => FileSystemEntity.isLinkSync(file + suffix))) {
        return;
      }
      final db = _db = sqlite3.open(file);
      db.execute('''
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        PRAGMA wal_autocheckpoint=256;
        CREATE TABLE IF NOT EXISTS covers (
          key TEXT PRIMARY KEY, device TEXT NOT NULL, touched INTEGER NOT NULL,
          value BLOB NOT NULL
        ) STRICT;
        CREATE INDEX IF NOT EXISTS last_used ON covers(touched);
      ''');
      _measure();
      _prune();
    } on FileSystemException {
      close();
    } on SqliteException {
      close();
    }
  }

  Future<void> checkRoot(Directory dir) async {
    final private = _root;
    if (private == null) return;
    final public = await dir.resolveSymbolicLinks();
    if (p.equals(private, public) ||
        p.isWithin(private, public) ||
        p.isWithin(public, private)) {
      throw const FormatException('共享目录不能与缩略图缓存目录重叠');
    }
  }

  void _measure() {
    final stats = _db!
        .select('SELECT count(*), sum(length(value)), max(touched) FROM covers')
        .single
        .values
        .toList();
    count = stats[0] as int;
    bytes = stats[1] as int? ?? 0;
    _serial = stats[2] as int? ?? 0;
  }

  void _prune() {
    final db = _db!;
    if (bytes <= capacity && count <= limit) return;
    // Trim in batches to amortize the cost when the cache is full.
    db.execute('BEGIN');
    try {
      for (final row in db.select(
        'SELECT key, length(value) AS n FROM covers ORDER BY touched',
      )) {
        db.execute('DELETE FROM covers WHERE key=?', [row['key']]);
        bytes -= row['n'] as int;
        count--;
        if (bytes <= capacity * 9 ~/ 10 && count <= limit * 9 ~/ 10) break;
      }
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      _measure();
      rethrow;
    }
  }

  Json? read(String key) {
    final db = _db;
    if (db == null) return null;
    try {
      final row = db.select('SELECT value FROM covers WHERE key=?', [
        key,
      ]).firstOrNull;
      if (row == null) return null;
      final value = jsonDecode(utf8.decode(row['value'] as List<int>)) as Json;
      db.execute('UPDATE covers SET touched=? WHERE key=?', [++_serial, key]);
      return value;
    } catch (_) {
      discard(key);
      return null;
    }
  }

  void discard(String key) {
    final db = _db;
    if (db == null) return;
    try {
      final deleted = db.select(
        'DELETE FROM covers WHERE key=? RETURNING length(value) AS n',
        [key],
      );
      if (deleted.isNotEmpty) {
        count--;
        bytes -= deleted.single['n'] as int;
      }
    } on SqliteException {
      close();
    }
  }

  void write(String key, String device, Json value) {
    final db = _db;
    if (db == null) return;
    try {
      final raw = utf8.encode(jsonEncode(value));
      if (raw.length > capacity) return;
      db.execute('INSERT OR IGNORE INTO covers VALUES (?,?,?,?)', [
        key,
        device,
        ++_serial,
        raw,
      ]);
      if (db.updatedRows > 0) {
        bytes += raw.length;
        count++;
      }
      _prune();
    } on SqliteException {
      // A disk-full / unwritable cache must not break file browsing.
      close();
    }
  }

  void clear([String? device]) {
    generation++;
    final db = _db;
    if (db == null) return;
    try {
      if (device != null) {
        db.execute('DELETE FROM covers WHERE device=?', [device]);
      } else {
        db.execute('DELETE FROM covers');
        db.execute('VACUUM');
        db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
      }
      _measure();
    } on SqliteException {
      close();
      if (device == null) throw const FormatException('无法清理缩略图缓存');
    }
  }

  void close() {
    generation++;
    _db?.close();
    _db = null;
    count = bytes = 0;
  }
}
