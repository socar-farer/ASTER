import 'dart:io';

import 'package:sqlite3/sqlite3.dart' as sql;

import '../failures.dart';
import '../logger.dart';
import 'schema.dart';

/// Thin, opinionated wrapper over `package:sqlite3`.
///
/// Why hand-rolled instead of an ORM: the interesting operations here are
/// compare-and-swap commits, ordered keyset pagination and FTS, all of which ORMs
/// either hide or make awkward. Raw SQL keeps those visible at the call site.
///
/// Transaction policy: writes go through [write], which opens one
/// `BEGIN IMMEDIATE` so two concurrent committers serialise at the SQLite level
/// rather than at the Dart level. Nested calls become savepoints.
class AppDatabase {
  AppDatabase(this.db, {AppLog? log}) : _log = log ?? AppLog();

  final sql.Database db;
  final AppLog _log;

  int _depth = 0;

  static AppDatabase open(
    String path, {
    AppLog? log,
    bool readOnly = false,
  }) {
    try {
      if (!readOnly) {
        final Directory dir = File(path).parent;
        if (!dir.existsSync()) dir.createSync(recursive: true);
      }
      // readWriteCreate, not readWrite: on a fresh install the file does not
      // exist yet, and plain readWrite fails with SQLITE_CANTOPEN ("unable to
      // open database file") before WAL setup can run.
      final sql.Database raw = sql.sqlite3.open(
        path,
        mode: readOnly ? sql.OpenMode.readOnly : sql.OpenMode.readWriteCreate,
      );
      final AppDatabase adb = AppDatabase(raw, log: log);
      adb._configure();
      adb.migrate();
      return adb;
    } on sql.SqliteException catch (e) {
      throw StorageException('cannot open database at $path: ${e.message}', cause: e);
    } on FileSystemException catch (e) {
      throw StorageException('cannot create database directory for $path: ${e.message}', cause: e);
    }
  }

  static AppDatabase inMemory({AppLog? log}) {
    final sql.Database raw = sql.sqlite3.openInMemory();
    final AppDatabase adb = AppDatabase(raw, log: log);
    adb._configure();
    adb.migrate();
    return adb;
  }

  void _configure() {
    db.execute('PRAGMA foreign_keys = ON');
    db.execute('PRAGMA journal_mode = WAL');
    db.execute('PRAGMA synchronous = NORMAL');
    db.execute('PRAGMA busy_timeout = 5000');
    db.execute('PRAGMA temp_store = MEMORY');
    db.execute('PRAGMA cache_size = -16000'); // ~16 MiB page cache
  }

  int get schemaVersion => db.userVersion;

  void migrate() {
    final int current = db.userVersion;
    final List<Migration> pending = kMigrations.where((Migration m) => m.version > current).toList()
      ..sort((Migration a, Migration b) => a.version.compareTo(b.version));
    if (pending.isEmpty) {
      _ensureFts();
      return;
    }
    for (final Migration m in pending) {
      write(() {
        for (final String stmt in m.statements) {
          db.execute(stmt);
        }
        db.userVersion = m.version;
      });
      _log.info('db', 'migrated to v${m.version} (${m.name})');
    }
    _ensureFts();
  }

  /// Full-text search over message bodies.
  ///
  /// `trigram` is what makes CJK search usable (substring match); bare
  /// `unicode61` splits on spaces and would make every Chinese sentence a single
  /// unmatchable token. Very old SQLite builds do not ship trigram, so we fall
  /// back rather than fail to open the app.
  void _ensureFts() {
    final int present = db
        .select("SELECT count(*) AS c FROM sqlite_master WHERE name = 'messages_fts'")
        .first['c'] as int;
    if (present > 0) return;

    for (final String tokenizer in <String>['trigram', 'unicode61']) {
      try {
        write(() {
          db.execute(
            "CREATE VIRTUAL TABLE messages_fts USING fts5(content, message_id UNINDEXED, story_id UNINDEXED, tokenize='$tokenizer')",
          );
          db.execute('''
            CREATE TRIGGER messages_fts_ai AFTER INSERT ON messages BEGIN
              INSERT INTO messages_fts(content, message_id, story_id)
              VALUES (new.content, new.id, new.story_id);
            END
          ''');
          db.execute('''
            CREATE TRIGGER messages_fts_ad AFTER DELETE ON messages BEGIN
              DELETE FROM messages_fts WHERE message_id = old.id;
            END
          ''');
          db.execute('''
            CREATE TRIGGER messages_fts_au AFTER UPDATE OF content ON messages BEGIN
              DELETE FROM messages_fts WHERE message_id = old.id;
              INSERT INTO messages_fts(content, message_id, story_id)
              VALUES (new.content, new.id, new.story_id);
            END
          ''');
          setMeta('fts_tokenizer', tokenizer);
          // Backfill rows written before FTS existed (only possible on upgrade).
          // Same transaction as the table creation: a crash between the two
          // would otherwise leave a permanently half-filled index.
          db.execute(
            'INSERT INTO messages_fts(content, message_id, story_id) '
            'SELECT content, id, story_id FROM messages '
            'WHERE id NOT IN (SELECT message_id FROM messages_fts)',
          );
        });
        _log.info('db', 'fts5 ready ($tokenizer)');
        return;
      } on sql.SqliteException catch (e) {
        _log.warn('db', 'fts5 with $tokenizer unavailable: ${e.message}');
        try {
          db.execute('DROP TABLE IF EXISTS messages_fts');
          db.execute('DROP TRIGGER IF EXISTS messages_fts_ai');
          db.execute('DROP TRIGGER IF EXISTS messages_fts_ad');
          db.execute('DROP TRIGGER IF EXISTS messages_fts_au');
        } on sql.SqliteException {
          // nothing left to clean up
        }
      }
    }
    _log.warn('db', 'full text search disabled: no usable tokenizer');
  }

  /// Read helper: returns plain maps so callers never depend on sqlite3's types.
  List<Map<String, Object?>> query(String sqlText, [List<Object?> params = const <Object?>[]]) {
    final sql.ResultSet rs = db.select(sqlText, params);
    return <Map<String, Object?>>[
      for (final sql.Row row in rs)
        <String, Object?>{for (final String c in rs.columnNames) c: row[c]},
    ];
  }

  Map<String, Object?>? queryOne(String sqlText, [List<Object?> params = const <Object?>[]]) {
    final List<Map<String, Object?>> rows = query(sqlText, params);
    return rows.isEmpty ? null : rows.first;
  }

  int scalarInt(String sqlText, [List<Object?> params = const <Object?>[]]) {
    final Object? v = db.select(sqlText, params).first.values.first;
    return v is int ? v : (v is num ? v.toInt() : 0);
  }

  /// Runs [body] inside one write transaction (or a savepoint when nested).
  T write<T>(T Function() body) {
    if (_depth > 0) {
      final String sp = 'sp_$_depth';
      db.execute('SAVEPOINT $sp');
      _depth += 1;
      try {
        final T result = body();
        db.execute('RELEASE $sp');
        return result;
      } catch (_) {
        db.execute('ROLLBACK TO $sp');
        db.execute('RELEASE $sp');
        rethrow;
      } finally {
        _depth -= 1;
      }
    }

    db.execute('BEGIN IMMEDIATE');
    _depth = 1;
    try {
      final T result = body();
      db.execute('COMMIT');
      return result;
    } catch (e) {
      try {
        db.execute('ROLLBACK');
      } on sql.SqliteException {
        // already rolled back
      }
      if (e is AppException) rethrow;
      if (e is sql.SqliteException) {
        throw StorageException('database write failed: ${e.message}', cause: e);
      }
      rethrow;
    } finally {
      _depth = 0;
    }
  }

  /// Read transaction: a consistent snapshot across several SELECTs.
  ///
  /// Shares the nesting counter with [write]: a `write` called inside a
  /// `readTx` becomes a savepoint instead of attempting a second `BEGIN`,
  /// which SQLite rejects outright.
  T readTx<T>(T Function() body) {
    if (_depth > 0) {
      return write(body);
    }
    db.execute('BEGIN');
    _depth = 1;
    try {
      final T result = body();
      db.execute('COMMIT');
      return result;
    } catch (e) {
      try {
        db.execute('ROLLBACK');
      } on sql.SqliteException {
        // ignore
      }
      rethrow;
    } finally {
      _depth = 0;
    }
  }

  String? meta(String key) {
    final Map<String, Object?>? row =
        queryOne('SELECT value FROM app_meta WHERE key = ?', <Object?>[key]);
    return row?['value'] as String?;
  }

  void setMeta(String key, String value) {
    db.execute(
      'INSERT INTO app_meta(key, value) VALUES(?, ?) '
      'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
      <Object?>[key, value],
    );
  }

  /// Removes all story content but keeps providers and app settings.
  void resetContent() {
    write(() {
      for (final String table in <String>[
        // v11 tables first (children before parents, all before branches/stories).
        'turn_beat_items',
        'turn_beats',
        'progress_events',
        'branch_variables',
        'branch_variable_snapshots',
        'edit_undo_snapshots',
        'banned_phrases',
        'turn_post_commit_tasks',
        'fact_candidates',
        'outline_suggestions',
        'state_patches',
        'state_snapshots',
        'locked_facts',
        'memory_records',
        'knowledge_entries',
        'narrative_beats',
        'narrative_threads',
        'offscreen_events',
        'derived_artifacts',
        'message_revisions',
        'turns',
        'request_ledger',
        'outbound_audit',
        'messages',
        'provider_grants',
        'branches',
        'stories',
        'lore_entries',
        'characters',
        'personas',
        'workshop_sessions',
        'outline_nodes',
        'story_outlines',
        'worlds',
      ]) {
        db.execute('DELETE FROM $table');
      }
      // Story-scoped presets/regex rules have no story FK; keep library globals.
      db.execute('DELETE FROM presets WHERE story_id IS NOT NULL');
      db.execute('DELETE FROM regex_rules WHERE story_id IS NOT NULL');
      // Rebuild inside the same transaction so a crash cannot leave the index
      // pointing at rows that no longer exist. Skipped when FTS is unavailable.
      final int fts = db
          .select("SELECT count(*) AS c FROM sqlite_master WHERE name = 'messages_fts'")
          .first['c'] as int;
      if (fts > 0) {
        db.execute("INSERT INTO messages_fts(messages_fts) VALUES('rebuild')");
      }
    });
  }

  void checkpoint() {
    try {
      db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    } on sql.SqliteException catch (e) {
      _log.warn('db', 'wal checkpoint failed: ${e.message}');
    }
  }

  void close() {
    try {
      checkpoint();
    } on Object {
      // closing anyway
    }
    db.dispose();
  }
}
