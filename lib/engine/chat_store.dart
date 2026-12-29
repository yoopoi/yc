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
  PreparedStatement? _insert, _releaseDraft, _update;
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

        -- Private, unpublished copies. Never indexed as messages or shown in
        -- conversation summaries. Token names are generated locally.
        CREATE TABLE IF NOT EXISTS chat_drafts (
          owner TEXT NOT NULL,
          token TEXT PRIMARY KEY,
          name TEXT NOT NULL
        ) STRICT;

        -- Snapshot polling only touches the newest row per conversation.
        CREATE TABLE IF NOT EXISTS conversations (
          peer TEXT PRIMARY KEY,
          latest INTEGER NOT NULL,
          read_through INTEGER NOT NULL DEFAULT 0,
          unread INTEGER NOT NULL DEFAULT 0
        ) WITHOUT ROWID;
      ''');
      // A read cursor avoids rewriting an entire backlog on the Flutter
      // isolate the first time a conversation is opened. Pre-upgrade per-row
      // receipts and messages which arrive already read remain authoritative.
      _connection = db;
      _initializeReceipts(db);
      _initializeSearch();
      await _cleanAttachments(db);
    } catch (_) {
      _connection = null;
      db.close();
      rethrow;
    }
  }

  void _initializeReceipts(Database db) {
    final columns = db
        .select('PRAGMA table_info(conversations)')
        .map((row) => row['name'])
        .toSet();
    if (!columns.contains('unread')) {
      _transaction(() {
        if (!columns.contains('read_through')) {
          db.execute(
            'ALTER TABLE conversations ADD COLUMN read_through INTEGER NOT NULL DEFAULT 0',
          );
        }
        db.execute('''
          ALTER TABLE conversations ADD COLUMN unread INTEGER NOT NULL DEFAULT 0;
          UPDATE conversations SET unread=(
            SELECT COUNT(*) FROM messages m
            WHERE m.peer=conversations.peer AND m.mine=0 AND m.is_read=0
            AND m.seq>conversations.read_through
          );
          DROP TRIGGER IF EXISTS advance_chat;
        ''');
      });
    }
    // The triggers share each write transaction. A replay ignored by the
    // unique constraint and a rolled-back import cannot inflate the badge.
    db.execute('''
        CREATE TRIGGER IF NOT EXISTS advance_chat AFTER INSERT ON messages
        BEGIN
          INSERT INTO conversations(peer, latest, unread)
          VALUES (NEW.peer, NEW.seq, NEW.mine=0 AND NEW.is_read=0)
          ON CONFLICT(peer) DO UPDATE SET
            latest=excluded.latest, unread=unread+excluded.unread;
        END;
        CREATE TRIGGER IF NOT EXISTS remove_unread AFTER DELETE ON messages
        WHEN OLD.mine=0 AND OLD.is_read=0
        BEGIN
          UPDATE conversations SET unread=unread-1
          WHERE peer=OLD.peer AND OLD.seq>read_through;
        END;
        CREATE TRIGGER IF NOT EXISTS change_unread AFTER UPDATE OF is_read ON messages
        WHEN NEW.mine=0 AND OLD.is_read<>NEW.is_read
        BEGIN
          UPDATE conversations SET unread=unread+OLD.is_read-NEW.is_read
          WHERE peer=NEW.peer AND NEW.seq>read_through;
        END;
        CREATE TEMP VIEW chat_rows AS
        SELECT m.*, c.read_through FROM messages m
        LEFT JOIN conversations c ON c.peer=m.peer
      ''');
  }

  void close() {
    _insert?.close();
    _releaseDraft?.close();
    _update?.close();
    _insert = _releaseDraft = _update = null;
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
    'read':
        row['is_read'] == 1 ||
        row['mine'] == 0 &&
            (row['seq'] as int) <= (row['read_through'] as int? ?? 0),
    if (row['favorite'] == 1) 'favorite': true,
    'lastUsed': ?row['last_used'],
  };

  void put(Json message) {
    final mine = message['mine'] as bool;
    final insert = _insert ??= _db.prepare('''
      INSERT INTO messages (peer,id,at,mine,kind,state,is_read,body)
      VALUES (?,?,?,?,?,?,?,?)
      ON CONFLICT(peer,id) DO NOTHING
    ''', persistent: true);
    insert.execute([
      message['peer'],
      message['id'],
      message['at'],
      mine ? 1 : 0,
      message['kind'],
      message['state'],
      mine || message['read'] == true ? 1 : 0,
      _body(message),
    ]);
  }

  /// Publish an entire share or draft together. Replaying after an interrupted
  /// launch is safe because every row has an immutable conversation/message ID.
  void putBatch(Iterable<Json> messages) => _transaction(() {
    for (final message in messages) {
      put(message);
      if (message['mine'] == true && message['kind'] == 'file') {
        final release = _releaseDraft ??= _db.prepare(
          'DELETE FROM chat_drafts WHERE owner=? AND token=?',
          persistent: true,
        );
        release.execute([message['peer'], message['id']]);
      }
    }
  });

  /// Reserve private destinations before moving picker copies into place.
  /// Publishing the batch simply transfers ownership, even for large videos.
  void reserveDrafts(String peer, Map<String, String> names) =>
      _transaction(() {
        for (final entry in names.entries) {
          if (!validId(peer) || !validId(entry.key)) {
            throw const FormatException('会话或文件无效');
          }
          _db.execute(
            'INSERT INTO chat_drafts(owner,token,name) VALUES (?,?,?)',
            [peer, entry.key, checkedName(entry.value)],
          );
        }
      });

  // Reuse the guarded, retryable unlink queue. On restart replay any durable
  // message batch first, so only genuinely abandoned drafts are removed.
  Future<void> discardDrafts([List<String>? tokens]) async {
    if (tokens != null && tokens.isEmpty) return;
    final db = _db;
    final where = tokens == null
        ? ''
        : ' WHERE token IN (${List.filled(tokens.length, '?').join(',')})';
    _transaction(() {
      db.execute(
        'INSERT OR IGNORE INTO chat_unlink(owner,token,name,local) '
        'SELECT owner,token,name,0 FROM chat_drafts$where',
        tokens ?? const [],
      );
      db.execute('DELETE FROM chat_drafts$where', tokens ?? const []);
    });
    await _cleanAttachments(db);
  }

  void _transaction(void Function() work) => _write(_db, work);

  // The transfer journal is already durable. Replaying it before network
  // startup needs a single commit, not one fsync per pending attachment.
  void restoreTransfers(void Function() replay) => _transaction(replay);

  static void _write(Database db, void Function() work) {
    db.execute('BEGIN IMMEDIATE');
    try {
      work();
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<void> eraseConversation(String peer, String self) =>
      _erase(peer, self, null);

  // Never delete the folder. It may contain unrelated files or exported
  // copies. Fully journal the owned drafts and messages in one transaction.
  Future<int> eraseAll(String self) async {
    if (!validId(self)) throw const FormatException('无效的本机身份');
    final db = _db;
    final count =
        db.select('SELECT count(*) FROM messages').single.values.first as int;
    if (count >= 500) {
      await _eraseLargeConversation(
        p.join(_base, 'messages.sqlite'),
        null,
        self,
      );
    } else {
      _eraseRows(db, null, self, const {}, false);
    }
    await _cleanAttachments(db);
    try {
      // DELETE alone leaves the old pages in the main database file.
      db.execute('VACUUM');
      db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    } on SqliteException {
      // Compaction can fail for lack of spare disk space. Deletion and the
      // retry journal are already committed and must not be reported as lost.
    }
    return count;
  }

  bool get pendingAttachmentCleanup =>
      _db.select('SELECT 1 FROM chat_unlink LIMIT 1').isNotEmpty;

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
    // Removing a contact revokes its grant before this call, and re-pairing
    // is blocked until cleanup completes. Keep the whole transaction atomic
    // without keeping Flutter busy writing thousands of scattered WAL pages.
    if (ids == null &&
        db.select('SELECT 1 FROM messages WHERE peer=? LIMIT 1 OFFSET 499', [
          peer,
        ]).isNotEmpty) {
      await _eraseLargeConversation(
        p.join(_base, 'messages.sqlite'),
        peer,
        self,
      );
    } else {
      _eraseRows(db, peer, self, selected, requireAll);
    }
    await _cleanAttachments(db);
  }

  // A static entry point prevents native handles being captured by the worker.
  static Future<void> _eraseLargeConversation(
    String path,
    String? peer,
    String self,
  ) => Isolate.run(() {
    _checkChatDatabase(path);
    final db = sqlite3.open(path, mode: OpenMode.readWrite);
    try {
      db.execute('PRAGMA busy_timeout=3000');
      db.execute('PRAGMA synchronous=FULL');
      _eraseRows(db, peer, self, const {}, false);
    } finally {
      db.close();
    }
  });

  static void _eraseRows(
    Database db,
    String? peer,
    String self,
    Set<String> selected,
    bool requireAll,
  ) {
    final where = peer == null
        ? '1'
        : selected.isEmpty
        ? 'peer=?'
        : 'peer=? AND id IN (${List.filled(selected.length, '?').join(',')})';
    final args = [?peer, ...selected];
    _write(db, () {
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
      if (peer == null) {
        db.execute('''
          INSERT OR IGNORE INTO chat_unlink(owner,token,name,local)
          SELECT owner,token,name,0 FROM chat_drafts;
          DELETE FROM chat_drafts;
          DELETE FROM conversations;
        ''');
        return;
      }
      // UNIQUE(peer,id) makes the affected-row count exact. On a stale ID
      // roll back both the DELETE and its attachment jobs before any file I/O.
      if (requireAll && db.updatedRows != selected.length) {
        throw const FormatException('所选消息已变化，请刷新后重试');
      }
      // The highest SQLite rowid can be reused after deletion. Never let a
      // read receipt for that row mark a future incoming message read.
      final latest = selected.isEmpty
          ? null
          : db.select(
              'SELECT seq FROM messages WHERE peer=? ORDER BY seq DESC LIMIT 1',
              [peer],
            ).firstOrNull?['seq'];
      if (latest == null) {
        db.execute('DELETE FROM conversations WHERE peer=?', [peer]);
      } else {
        db.execute(
          'UPDATE conversations SET latest=?, read_through=min(read_through,?) WHERE peer=?',
          [latest, latest, peer],
        );
      }
    });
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
    if (patch['read'] == false) {
      // A direct request to reopen an older, read message creates a gap in
      // the contiguous receipt. Materialize it only on this exceptional path.
      _transaction(() {
        final rows = _db.select(
          '''
          SELECT read_through FROM chat_rows
          WHERE peer=? AND id=? AND mine=0 AND seq<=read_through
        ''',
          [peer, id],
        );
        if (rows.isNotEmpty) {
          _db.execute(
            'UPDATE messages SET is_read=1 WHERE peer=? AND mine=0 AND is_read=0 AND seq<=?',
            [peer, rows.single['read_through']],
          );
          _db.execute('UPDATE conversations SET read_through=0 WHERE peer=?', [
            peer,
          ]);
        }
        _applyUpdate(id, peer, patch);
      });
      return;
    }
    _applyUpdate(id, peer, patch);
  }

  void _applyUpdate(String id, String peer, Json patch) {
    final body = _body(patch);
    final statement = _update ??= _db.prepare('''
      UPDATE messages SET
        state=coalesce(?,state),
        is_read=coalesce(?,is_read),
        body=CASE WHEN ? IS NULL THEN body ELSE json_patch(body,?) END
      WHERE peer=? AND id=?
    ''', persistent: true);
    statement.execute([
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
    ]);
  }

  Json? get(String id, String peer) {
    final rows = _db.select('SELECT * FROM chat_rows WHERE peer=? AND id=?', [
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
      SELECT * FROM chat_rows WHERE peer=?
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
    SELECT m.*, c.read_through, c.unread
    FROM conversations c JOIN messages m ON m.seq=c.latest
    ORDER BY m.seq DESC
  ''')
      .map((row) => _message(row)..['unread'] = row['unread'])
      .toList();

  void read(String peer) {
    // Avoid contending for the writer lock during a different chat's cleanup.
    if (_db.select('SELECT 1 FROM conversations WHERE peer=? AND unread>0', [
      peer,
    ]).isEmpty) {
      return;
    }
    _db.execute(
      'UPDATE conversations SET read_through=latest, unread=0 WHERE peer=? AND unread>0',
      [peer],
    );
  }
}
