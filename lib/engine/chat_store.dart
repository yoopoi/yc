import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../chat_types.dart';
import 'mesh.dart' show validId;
import 'storage.dart' show Json, checkSyncEntry, checkedName;

part 'chat_search.dart';

/// Private message history. The sequence is local insertion order, independent
/// of clock skew on the peer. A retransmission never moves the original row.
class ChatStore {
  ChatStore(this.root);

  final Directory root;
  late String _base;
  Database? _connection;
  Database get _db => _connection ?? (throw StateError('聊天数据库未打开'));

  Future<void> open() async {
    await root.create(recursive: true);
    if (_connection != null) return;
    final file = p.join(root.path, 'messages.sqlite');
    // A redirected database or journal could put private history in a share.
    _checkChatDatabase(file);
    _base = root.resolveSymbolicLinksSync();
    final db = sqlite3.open(file);
    try {
      db.execute('PRAGMA busy_timeout=3000');
      db.execute('PRAGMA journal_mode=WAL');
      db.execute('PRAGMA synchronous=FULL');
      db.execute(r'''
        CREATE TABLE IF NOT EXISTS messages (
          seq INTEGER PRIMARY KEY,
          peer TEXT NOT NULL CHECK (length(peer) > 0),
          id TEXT NOT NULL CHECK (length(id) > 0),
          at INTEGER NOT NULL,
          mine INTEGER NOT NULL CHECK (mine IN (0, 1)),
          kind TEXT NOT NULL CHECK (kind IN ('text','file')),
          state TEXT NOT NULL,
          is_read INTEGER NOT NULL CHECK (is_read IN (0, 1)),
          body TEXT NOT NULL,
          UNIQUE(peer, id)
        ) STRICT;
        CREATE INDEX IF NOT EXISTS history ON messages(peer, seq);
        CREATE INDEX IF NOT EXISTS outgoing_text ON messages(seq)
          WHERE mine=1 AND kind='text' AND state='sending';
        CREATE INDEX IF NOT EXISTS outgoing_per_peer ON messages(peer, seq)
          WHERE mine=1 AND kind='text' AND state='sending';
        CREATE INDEX IF NOT EXISTS unread_messages ON messages(peer)
          WHERE mine=0 AND is_read=0;
        CREATE INDEX IF NOT EXISTS shared_chat_attachment
          ON messages(json_extract(body, '$.localAttachment'))
          WHERE mine=1 AND kind='file';

        -- No absolute paths. Only a file owned by a deleted message may be
        -- unlinked, even if the application restarts before cleanup finishes.
        CREATE TABLE IF NOT EXISTS chat_unlink (
          job INTEGER PRIMARY KEY,
          owner TEXT NOT NULL,
          token TEXT NOT NULL,
          name TEXT NOT NULL,
          local INTEGER NOT NULL CHECK(local IN (0,1)),
          UNIQUE(owner, token, name)
        ) STRICT;

        -- Snapshot polling should only touch the newest row per conversation
        -- and the unread index, even for large archived histories.
        CREATE TABLE IF NOT EXISTS conversations (
          peer TEXT PRIMARY KEY,
          latest INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE TRIGGER IF NOT EXISTS advance_chat AFTER INSERT ON messages
        BEGIN
          INSERT INTO conversations(peer, latest) VALUES (NEW.peer, NEW.seq)
          ON CONFLICT(peer) DO UPDATE SET latest=excluded.latest;
        END;
      ''');
      _connection = db;
      _initializeSearch();
      await _cleanAttachments(db);
    } catch (_) {
      _connection = null;
      db.close();
      rethrow;
    }
  }

  void close() {
    _connection?.close();
    _connection = null;
  }

  // Indexed fields stay in their own columns. Optional attachment metadata
  // can evolve without rewriting the history or the unread index.
  static const _columns = {
    'id',
    'peer',
    'at',
    'mine',
    'kind',
    'state',
    'read',
    'seq',
    'unread',
    'favorite',
    'lastUsed',
  };

  static String _body(Json message) =>
      jsonEncode(Json.of(message)..removeWhere((k, _) => _columns.contains(k)));

  static Json _message(Row row) => {
    ...jsonDecode(row['body'] as String) as Json,
    'id': row['id'],
    'peer': row['peer'],
    'at': row['at'],
    'mine': row['mine'] == 1,
    'kind': row['kind'],
    'state': row['state'],
    'read': row['is_read'] == 1,
    if (row['favorite'] == 1) 'favorite': true,
    'lastUsed': ?row['last_used'],
  };

  void put(Json message) {
    final mine = message['mine'] as bool;
    _db.execute(
      '''
      INSERT INTO messages (peer,id,at,mine,kind,state,is_read,body)
      VALUES (?,?,?,?,?,?,?,?)
      ON CONFLICT(peer,id) DO NOTHING
    ''',
      [
        message['peer'],
        message['id'],
        message['at'],
        mine ? 1 : 0,
        message['kind'],
        message['state'],
        mine || message['read'] == true ? 1 : 0,
        _body(message),
      ],
    );
  }

  /// Publish the entire system share together. Replaying after an interrupted
  /// launch is safe because every row has an immutable conversation/message ID.
  void putBatch(Iterable<Json> messages) => _transaction(() {
    for (final message in messages) {
      put(message);
    }
  });

  void _transaction(void Function() work) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      work();
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<void> eraseConversation(String peer, String self) =>
      _erase(peer, self, null);

  Future<void> eraseMessage(String peer, String self, String messageId) =>
      _erase(peer, self, [messageId]);

  /// An outdated multi-selection must never remove only part of the batch.
  Future<void> eraseMessages(String peer, String self, List<String> ids) =>
      _erase(peer, self, ids, requireAll: true);

  Future<void> _erase(
    String peer,
    String self,
    List<String>? ids, {
    bool requireAll = false,
  }) async {
    if (!validId(peer) || !validId(self) || (ids == null && peer == self)) {
      throw const FormatException('无效的会话或消息');
    }
    final selected = <String>{};
    if (ids != null) {
      if (ids.isEmpty) throw const FormatException('请选择要删除的消息');
      for (final id in ids) {
        if (!validId(id)) throw const FormatException('无效的消息');
        selected.add(id);
        if (selected.length > 100) {
          throw const FormatException('一次最多删除 100 条消息');
        }
      }
    }
    final db = _db;
    final where = ids == null
        ? 'peer=?'
        : 'peer=? AND id IN (${List.filled(selected.length, '?').join(',')})';
    final args = [peer, ...selected];
    _transaction(() {
      // Mirror _chatContent: only our outgoing messages may refer to a
      // shared copy under self. Never use a saved/exported path from a row.
      db.execute(
        '''
        WITH files AS (
          SELECT peer, id, json_extract(body,'\$.name') AS name,
            CASE WHEN mine=1 THEN json_extract(body,'\$.localAttachment') END AS ref
          FROM messages WHERE $where AND kind='file'
            AND length(id)=64 AND id NOT GLOB '*[^a-f0-9]*'
        )
        INSERT OR IGNORE INTO chat_unlink(owner,token,name,local)
        SELECT CASE WHEN ref IS NULL THEN peer ELSE ? END, coalesce(ref,id), name,
          peer=? OR ref IS NOT NULL
        FROM files WHERE typeof(name)='text' AND (ref IS NULL OR typeof(ref)='text')
      ''',
        [...args, self, self],
      );
      db.execute('DELETE FROM messages WHERE $where', args);
      // UNIQUE(peer,id) makes the affected-row count exact. On a stale ID
      // roll back both the DELETE and its attachment jobs before any file I/O.
      if (requireAll && db.updatedRows != selected.length) {
        throw const FormatException('所选消息已变化，请刷新后重试');
      }
      db.execute('DELETE FROM conversations WHERE peer=?', [peer]);
      if (ids != null) {
        db.execute(
          '''
          INSERT INTO conversations(peer,latest)
          SELECT peer,seq FROM messages WHERE peer=? ORDER BY seq DESC LIMIT 1
        ''',
          [peer],
        );
      }
    });
    await _cleanAttachments(db);
  }

  // Commit the message removal first. Keep failed unlinks for the next open,
  // checking references again in case a share was restored after a crash.
  Future<void> _cleanAttachments(Database db) async {
    var cursor = 0;
    while (_connection == db) {
      if (db.select('SELECT 1 FROM chat_unlink WHERE job>? LIMIT 1', [
        cursor,
      ]).isEmpty) {
        return;
      }
      _transaction(() {
        final rows = db.select(
          r'''
          SELECT job, owner, token, name,
            EXISTS(SELECT 1 FROM messages WHERE peer=u.owner AND id=u.token)
            OR (u.local=1 AND EXISTS(SELECT 1 FROM messages WHERE mine=1 AND kind='file'
              AND json_extract(body,'$.localAttachment')=u.token)) AS retained
          FROM chat_unlink u WHERE job>? ORDER BY job LIMIT 12
        ''',
          [cursor],
        );
        for (final row in rows) {
          cursor = row['job'] as int;
          if (row['retained'] == 0) {
            try {
              _unlink(row['owner'], row['token'], row['name']);
            } on FileSystemException {
              continue; // The file may still be open on Windows.
            } on FormatException {
              // Refuse malformed names, links and reparse points permanently.
            }
          }
          db.execute('DELETE FROM chat_unlink WHERE job=?', [cursor]);
        }
      });
      // No SQLite lock or unverified filesystem target survives an await.
      await Future<void>.delayed(Duration.zero);
    }
  }

  void _unlink(String owner, String token, String name) {
    if (!validId(owner) || !validId(token)) return;
    checkedName(name);
    final files = Directory(p.join(_base, 'Files'));
    final file = File(p.join(files.path, owner, token, name));
    for (final dir in [
      Directory(_base),
      files,
      file.parent.parent,
      file.parent,
    ]) {
      if (FileSystemEntity.typeSync(dir.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        return;
      }
      checkSyncEntry(dir.path);
    }
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (type == FileSystemEntityType.file) {
      checkSyncEntry(file.path);
      if (!p.equals(file.path, file.resolveSymbolicLinksSync())) return;
      file.deleteSync();
    } else if (type != FileSystemEntityType.notFound) {
      return;
    }
    try {
      // Never traverse a directory. Keep unexpected siblings and saved copies.
      file.parent.deleteSync();
    } on FileSystemException {
      // The attachment itself is gone.
    }
  }

  /// Never overwrite the identity, direction or original timestamp.
  void update(String id, String peer, Json patch) {
    final body = _body(patch);
    _db.execute(
      '''
      UPDATE messages SET
        state=coalesce(?,state),
        is_read=coalesce(?,is_read),
        body=CASE WHEN ? IS NULL THEN body ELSE json_patch(body,?) END
      WHERE peer=? AND id=?
    ''',
      [
        patch['state'],
        switch (patch['read']) {
          true => 1,
          false => 0,
          _ => null,
        },
        body == '{}' ? null : body,
        body,
        peer,
        id,
      ],
    );
  }

  Json? get(String id, String peer) {
    final rows = _db.select('SELECT * FROM messages WHERE peer=? AND id=?', [
      peer,
      id,
    ]);
    return rows.isEmpty ? null : _message(rows.first);
  }

  /// Use chatList's insertion order, including ties in the local clock.
  /// Only the selection is materialized, even across distant history pages.
  List<String> orderedIds(String peer, Set<String> ids) {
    if (ids.isEmpty) return [];
    final slots = List.filled(ids.length, '?').join(',');
    final rows = _db.select(
      'SELECT id FROM messages WHERE peer=? AND id IN ($slots) ORDER BY seq',
      [peer, ...ids],
    );
    return [for (final row in rows) row['id'] as String];
  }

  List<Json> list(
    String peer, {
    int limit = 100,
    String? before,
    String? after,
  }) {
    if (limit <= 0) return [];
    if (before != null && after != null) throw const FormatException('分页位置无效');
    final rows = _db.select(
      '''
      SELECT * FROM messages WHERE peer=?
      ${before == null ? '' : 'AND seq < (SELECT seq FROM messages WHERE peer=? AND id=?)'}
      ${after == null ? '' : 'AND seq > (SELECT seq FROM messages WHERE peer=? AND id=?)'}
      ORDER BY seq ${after == null ? 'DESC' : 'ASC'} LIMIT ?
    ''',
      [
        peer,
        if (before != null) ...[peer, before],
        if (after != null) ...[peer, after],
        limit,
      ],
    );
    return (after == null ? rows.reversed : rows).map(_message).toList();
  }

  /// Dispatch reads a single row by index, even when another conversation
  /// contains thousands of offline messages.
  Json? nextText(String peer) {
    final row = _db
        .select(
          '''
      SELECT * FROM messages
      WHERE peer=? AND mine=1 AND kind='text' AND state='sending'
      ORDER BY seq LIMIT 1
    ''',
          [peer],
        )
        .firstOrNull;
    return row == null ? null : _message(row);
  }

  void failPendingTexts(String peer) => _db.execute(
    '''
    UPDATE messages SET state='error'
    WHERE peer=? AND mine=1 AND kind='text' AND state='sending'
  ''',
    [peer],
  );

  List<Json> pending() => _db
      .select('''
    SELECT * FROM messages
    WHERE mine=1 AND kind='text' AND state='sending' ORDER BY seq
  ''')
      .map(_message)
      .toList();

  List<Json> summaries() => _db
      .select('''
    SELECT m.*, (
      SELECT COUNT(*) FROM messages u
      WHERE u.peer=c.peer AND u.mine=0 AND u.is_read=0
    ) AS unread
    FROM conversations c JOIN messages m ON m.seq=c.latest
    ORDER BY m.seq DESC
  ''')
      .map((row) => _message(row)..['unread'] = row['unread'])
      .toList();

  void read(String peer) {
    _db.execute(
      'UPDATE messages SET is_read=1 WHERE peer=? AND mine=0 AND is_read=0',
      [peer],
    );
  }
}
