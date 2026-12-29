part of 'chat_store.dart';

void _checkChatDatabase(String file) {
  if (FileSystemEntity.isLinkSync(p.dirname(file)) ||
      const [
        '',
        '-wal',
        '-shm',
        '-journal',
      ].any((suffix) => FileSystemEntity.isLinkSync(file + suffix))) {
    throw const FileSystemException('聊天存储不允许使用链接');
  }
}

extension ChatHistory on ChatStore {
  // The metadata lives on the original row, so erasing a message or a
  // conversation cannot leave an orphan favorite or a stale recent item.
  void _initializeSearch() {
    final columns = _db
        .select('PRAGMA table_info(messages)')
        .map((r) => r['name'])
        .toSet();
    if (!columns.contains('favorite') || !columns.contains('last_used')) {
      _transaction(() {
        if (!columns.contains('favorite')) {
          _db.execute(
            'ALTER TABLE messages ADD COLUMN favorite INTEGER NOT NULL DEFAULT 0',
          );
        }
        if (!columns.contains('last_used')) {
          _db.execute('ALTER TABLE messages ADD COLUMN last_used INTEGER');
        }
      });
    }
    _db.execute('''
      CREATE INDEX IF NOT EXISTS chat_favorites ON messages(peer,seq) WHERE favorite=1;
      CREATE INDEX IF NOT EXISTS chat_recent ON messages(peer,last_used,seq)
        WHERE last_used IS NOT NULL;
      CREATE INDEX IF NOT EXISTS chat_attachments ON messages(peer,seq) WHERE kind='file';
    ''');
  }

  void setFavorite(String peer, String id, bool value) {
    _db.execute('UPDATE messages SET favorite=? WHERE peer=? AND id=?', [
      value ? 1 : 0,
      peer,
      id,
    ]);
    if (_db.updatedRows == 0) throw const FormatException('消息已删除或不存在');
  }

  void markUsed(String peer, String id, int time) {
    _db.execute(
      "UPDATE messages SET last_used=? WHERE peer=? AND id=? AND kind='file'",
      [time, peer, id],
    );
  }

  Json locate(String peer, String id) {
    final row = get(id, peer);
    if (row == null || row['deleted'] == true) {
      throw const FormatException('原消息已被删除');
    }
    final previous = list(peer, before: id, limit: 50);
    final newer = _db
        .select(
          '''
      SELECT 1 FROM messages WHERE peer=? AND seq >
        (SELECT seq FROM messages WHERE peer=? AND id=?) LIMIT 1
    ''',
          [peer, peer, id],
        )
        .isNotEmpty;
    return {
      'messages': [...previous.skip(previous.length == 50 ? 1 : 0), row],
      'older': previous.length == 50,
      'newer': newer,
    };
  }

  /// The worker returns only the primary keys of one bounded page. Re-fetch
  /// the rows from the live store: an item can be deleted as a query runs,
  /// and SQLite may reuse the largest rowid for an unrelated new message.
  Future<Json> search(Json filters, Set<String> peers) async {
    final connection = _db;
    final plan = _SearchQuery(filters, peers);
    final hits = await _readHistory(p.join(_base, 'messages.sqlite'), plan);
    if (!identical(connection, _connection)) {
      throw const FormatException('会话已关闭');
    }
    if (hits.isEmpty) return {'messages': <Json>[]};
    final more = hits.length > plan.limit;
    final page = hits.take(plan.limit);
    final rows = _db.select(
      'SELECT * FROM chat_rows WHERE seq IN (${List.filled(page.length, '?').join(',')})',
      [for (final hit in page) hit.seq],
    );
    final bySeq = {for (final row in rows) row['seq']: row};
    final messages = <Json>[];
    for (final hit in page) {
      final row = bySeq[hit.seq];
      if (row == null || row['peer'] != hit.peer || row['id'] != hit.id) {
        continue;
      }
      final message = ChatStore._message(row);
      if (message['deleted'] == true ||
          filters['category'] == 'favorites' && row['favorite'] != 1) {
        continue;
      }
      messages.add({
        ...message,
        'seq': hit.seq,
        'favorite': row['favorite'] == 1,
      });
    }
    return {'messages': messages, if (more) 'cursor': plan.cursor(page.last)};
  }
}

typedef _SearchHit = ({int seq, String id, String peer, int? used});

const _categories = {
  'all',
  'files',
  'media',
  'image',
  'video',
  'document',
  'archive',
  'code',
  'links',
  'recent',
  'favorites',
};
const _fileName = r"json_extract(body,'$.name')";
const _text = r"json_extract(body,'$.text')";

class _SearchQuery {
  _SearchQuery(Json filters, Set<String> peers) {
    final query = filters['query'] ?? '';
    final device = filters['device'];
    final category = filters['category'] ?? 'all';
    final from = filters['from'], until = filters['until'];
    final anchor = filters['anchor'], direction = filters['direction'];
    final available = filters['availableOnly'] ?? false;
    final count = filters['limit'] ?? 40;
    if (peers.isEmpty ||
        device != null && !peers.contains(device) ||
        query is! String ||
        query.length > 8000 ||
        query.contains('\x00') ||
        !_categories.contains(category) ||
        count is! int ||
        count < 1 ||
        count > 100 ||
        from != null && from is! int ||
        until != null && until is! int ||
        from != null && until != null && from >= until ||
        available is! bool ||
        (anchor != null || direction != null) &&
            (device == null ||
                !validId(anchor) ||
                !const {'older', 'newer'}.contains(direction) ||
                category == 'recent')) {
      throw const FormatException('聊天筛选条件无效');
    }
    limit = count;
    final search = query.trim().toLowerCase();
    final recent = category == 'recent';
    final ascending = direction == 'newer';
    final op = ascending ? '>' : '<';
    final order = ascending ? 'ASC' : 'DESC';
    final conditions = <String>[];
    void where(String clause, [List<Object?> values = const []]) {
      conditions.add(clause);
      args.addAll(values);
    }

    if (device != null) {
      where('peer=?', [device]);
    } else {
      // Across several peers, walking the per-peer history index forces
      // SQLite to merge candidate lists, often scanning a whole conversation
      // for each peer. A rowid walk can stop at the first complete page and
      // keeps sparse matches sequential. Preserve selective partial indexes
      // for favorites, recents and unfiltered attachment categories.
      final global =
          peers.length > 1 &&
          !recent &&
          category != 'favorites' &&
          (category == 'all' || category == 'links' || search.isNotEmpty);
      where(
        '${global ? '+' : ''}peer IN (${List.filled(peers.length, '?').join(',')})',
        peers.toList(),
      );
    }
    // Match the date displayed in the chosen tab. A file sent years ago can
    // still have been opened today.
    final date = recent ? 'last_used' : 'at';
    if (from != null) where('$date>=?', [from]);
    if (until != null) where('$date<?', [until]);
    if (anchor != null) {
      where('seq $op (SELECT seq FROM messages WHERE peer=? AND id=?)', [
        device,
        anchor,
      ]);
    }
    if (available) where("kind='file' AND (mine=1 OR state='complete')");
    switch (category) {
      case 'all':
        break;
      case 'links':
        where("kind='text' AND (body LIKE '%http%' OR body LIKE '%www.%')");
      case 'favorites':
        where('favorite=1');
      case 'recent':
        where("kind='file' AND last_used IS NOT NULL");
      default:
        where("kind='file'");
    }

    if (search.isNotEmpty) {
      // Literal substring matching supports single Chinese characters and
      // punctuation without treating %, _ or quotes as search operators.
      final field = switch (category) {
        'all' ||
        'favorites' => "CASE kind WHEN 'text' THEN $_text ELSE $_fileName END",
        'links' => _text,
        _ => _fileName,
      };
      final folding =
          search.runes.any(
            (c) =>
                c > 127 &&
                String.fromCharCode(c).toUpperCase() != String.fromCharCode(c),
          )
          ? 'unicode_lower'
          : 'lower';
      final literal = folding == 'lower' && !RegExp('[a-z]').hasMatch(search);
      if (literal) {
        // Discard obvious misses without parsing JSON. Bodies with escapes
        // must always go through the real field matcher (e.g. \u4f60).
        where(r"(instr(body,?)>0 OR instr(body,'\')>0)", [search]);
      }
      final folded = literal ? field : '$folding($field)';
      where('instr($folded,?)>0', [search]);
    }
    // Only cross the SQLite/Dart boundary for surviving rows.
    switch (category) {
      case 'links':
        where('has_link($_text)');
      case 'media':
        where("file_type($_fileName) IN ('image','video')");
      case 'image' || 'video' || 'document' || 'archive' || 'code':
        where('file_type($_fileName)=?', [category]);
    }
    // A cursor is an exclusive keyset position scoped to these filters. It
    // carries no message content and remains valid if its last item is erased.
    scope = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              device,
              category,
              search,
              from,
              until,
              anchor,
              direction,
              available,
            ]),
          ),
        )
        .toString();
    final cursor = filters['cursor'];
    if (cursor != null) {
      final parts = cursor is String && cursor.length < 128
          ? cursor.split(':')
          : const <String>[];
      final seq = parts.length == 3 ? int.tryParse(parts[1]) : null;
      final used = parts.length == 3 ? int.tryParse(parts[2]) : null;
      if (seq == null || seq <= 0 || used == null || parts.first != scope) {
        throw const FormatException('无效的搜索游标，请刷新');
      }
      if (recent) {
        where('(last_used,seq)<(?,?)', [used, seq]);
      } else {
        where('seq $op ?', [seq]);
      }
    }
    sql =
        '''
      SELECT seq,peer,id,last_used FROM messages
      WHERE ${conditions.join(' AND ')}
      ORDER BY ${recent ? 'last_used DESC,' : ''} seq $order LIMIT ?
    ''';
    args.add(limit + 1);
  }

  late final String scope;
  late final int limit;
  late final String sql;
  final args = <Object?>[];
  String cursor(_SearchHit row) => '$scope:${row.seq}:${row.used ?? 0}';
}

// A private read-only WAL snapshot keeps even a short one-character search
// off the Flutter isolate. No SQLite handle, chat folder or raw SQL comes
// from a peer or the UI. Only keys for matching rows cross isolate boundaries.
Future<List<_SearchHit>> _readHistory(String file, _SearchQuery plan) =>
    Isolate.run(() {
      _checkChatDatabase(file);
      final db = sqlite3.open(file, mode: OpenMode.readOnly);
      try {
        db.execute('PRAGMA busy_timeout=3000');
        void register(String name, Object Function(String) f) {
          db.createFunction(
            functionName: name,
            argumentCount: const AllowedArgumentCount(1),
            deterministic: true,
            function: (args) =>
                args.first is String ? f(args.first as String) : null,
          );
        }

        register('file_type', chatFileType);
        register('has_link', (s) => chatLinks(s).isNotEmpty ? 1 : 0);
        register('unicode_lower', (s) => s.toLowerCase());
        return [
          for (final row in db.select(plan.sql, plan.args))
            (
              seq: row['seq'] as int,
              id: row['id'] as String,
              peer: row['peer'] as String,
              used: row['last_used'] as int?,
            ),
        ];
      } finally {
        db.close();
      }
    });
