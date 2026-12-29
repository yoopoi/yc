import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'storage.dart' show Json;

typedef Versions = (String?, String?);

/// Private journal for the coordinating device. A path is acknowledged only
/// after a verified commit, or a deliberate decision to keep distinct copies.
class SyncStore {
  Database? _connection;
  Database get _db => _connection ?? (throw StateError('同步数据库未打开'));
  String? _root;
  Future<void> open(String? location, Directory shared) async {
    if (location == null) {
      _connection = sqlite3.openInMemory();
    } else {
      if (await FileSystemEntity.isLink(location)) {
        throw const FormatException('同步记录目录不可用');
      }
      _root = await (await Directory(
        location,
      ).create(recursive: true)).resolveSymbolicLinks();
      if (await shared.exists()) await checkRoot(shared);
      final path = p.join(_root!, 'folders.sqlite');
      if ([
        '',
        '-journal',
        '-wal',
        '-shm',
      ].any((s) => FileSystemEntity.isLinkSync(path + s))) {
        throw const FormatException('同步记录不允许使用链接');
      }
      _connection = sqlite3.open(path);
    }
    _db.execute('''
      PRAGMA journal_mode=WAL;
      PRAGMA synchronous=FULL;
      PRAGMA foreign_keys=ON;
      CREATE TABLE IF NOT EXISTS jobs (
        id TEXT PRIMARY KEY, data TEXT NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS versions (
        job TEXT NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
        path TEXT NOT NULL, local TEXT, remote TEXT,
        PRIMARY KEY(job,path)
      ) WITHOUT ROWID;
    ''');
  }

  Future<void> checkRoot(Directory dir) async {
    final root = _root;
    if (root == null) return;
    final folder = await dir.resolveSymbolicLinks();
    if (p.equals(folder, root) ||
        p.isWithin(folder, root) ||
        p.isWithin(root, folder)) {
      throw const FormatException('共享目录不能与同步记录目录重叠');
    }
  }

  List<Json> jobs() => [
    for (final row in _db.select('SELECT data FROM jobs ORDER BY rowid DESC'))
      jsonDecode(row['data'] as String) as Json,
  ];

  Map<String, Versions> load(String job) => {
    for (final row in _db.select('SELECT * FROM versions WHERE job=?', [job]))
      row['path'] as String: (
        row['local'] as String?,
        row['remote'] as String?,
      ),
  };

  void save(Json job) {
    _db.execute(
      'INSERT INTO jobs(id,data) VALUES (?,?) ON CONFLICT(id) DO UPDATE SET data=excluded.data',
      [job['id'], jsonEncode(job)],
    );
  }

  void commit(Json job, Map<String, Versions> changes) {
    if (changes.isEmpty) {
      save(job);
      return;
    }
    final put = _db.prepare(
      'INSERT OR REPLACE INTO versions(job,path,local,remote) VALUES (?,?,?,?)',
    );
    final drop = _db.prepare('DELETE FROM versions WHERE job=? AND path=?');
    try {
      _db.execute('BEGIN IMMEDIATE');
      try {
        save(job);
        changes.forEach((path, pair) {
          if (pair == (null, null)) {
            drop.execute([job['id'], path]);
          } else {
            put.execute([job['id'], path, pair.$1, pair.$2]);
          }
        });
        _db.execute('COMMIT');
      } catch (_) {
        _db.execute('ROLLBACK');
        rethrow;
      }
    } finally {
      put.close();
      drop.close();
    }
  }

  void remove(String job) => _db.execute('DELETE FROM jobs WHERE id=?', [job]);
  void close() {
    _connection?.close();
    _connection = null;
    _root = null;
  }
}
