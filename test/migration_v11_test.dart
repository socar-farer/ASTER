// schema v11 纯加法迁移测试：
// 1. 真实 v10 文件库升级到 v11，旧表旧列逐值不变，完整性/外键检查通过；
// 2. 新表/新列齐全，v11 语句严格限定三类前缀；
// 3. 恢复 v10 备份文件后重新 open 自动升 v11 且数据完整；
// 4. 新 DAO（Beat/Progress/Auxiliary）关键语义可用。
import 'dart:io';

import 'package:aster_rp/core/domain/common.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/message_swipe.dart';
import 'package:aster_rp/core/domain/narrative_segments.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/turn_beat.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/beat_dao.dart';
import 'package:aster_rp/core/persistence/auxiliary_dao.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/messages_dao.dart';
import 'package:aster_rp/core/persistence/progress_dao.dart';
import 'package:aster_rp/core/persistence/schema.dart';
import 'package:aster_rp/core/persistence/stories_dao.dart';
import 'package:aster_rp/core/persistence/swipes_dao.dart';
import 'package:aster_rp/core/persistence/worlds_dao.dart';
import 'package:sqlite3/sqlite3.dart' as sql;
import 'package:test/test.dart';

final DateTime _t0 = DateTime.utc(2026, 12, 1, 12);

List<Map<String, Object?>> _queryRaw(sql.Database raw, String sqlText) {
  final sql.ResultSet rs = raw.select(sqlText);
  return <Map<String, Object?>>[
    for (final sql.Row r in rs) <String, Object?>{for (final String c in rs.columnNames) c: r[c]},
  ];
}

Set<String> _columnsApp(AppDatabase db, String table) => db
    .query('PRAGMA table_info($table)')
    .map<String>((Map<String, Object?> r) => r['name']! as String)
    .toSet();

Map<String, ({List<String> columns, List<Map<String, Object?>> rows})> _snapshotV10(
  sql.Database raw,
) {
  final List<String> tables = _queryRaw(
    raw,
    "SELECT name FROM sqlite_master WHERE type = 'table' "
    "AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'messages_fts%' ORDER BY name",
  ).map((Map<String, Object?> r) => r['name']! as String).toList(growable: false);

  final Map<String, ({List<String> columns, List<Map<String, Object?>> rows})> out =
      <String, ({List<String> columns, List<Map<String, Object?>> rows})>{};
  for (final String table in tables) {
    final List<String> cols = _queryRaw(raw, 'PRAGMA table_info("$table")')
        .map((Map<String, Object?> r) => r['name']! as String)
        .toList(growable: false);
    final List<Map<String, Object?>> rows = _queryRaw(raw, 'SELECT * FROM "$table" ORDER BY rowid')
        .map(
            (Map<String, Object?> row) => <String, Object?>{for (final String c in cols) c: row[c]})
        .toList(growable: false);
    out[table] = (columns: cols, rows: rows);
  }
  return out;
}

String _createV10Database(String path) {
  final sql.Database raw = sql.sqlite3.open(path);
  try {
    raw.execute('PRAGMA foreign_keys = ON');
    raw.execute('PRAGMA journal_mode = DELETE');
    for (final Migration m in kMigrations.where((Migration m) => m.version <= 10)) {
      for (final String stmt in m.statements) {
        raw.execute(stmt);
      }
    }
    raw.execute('PRAGMA user_version = 10');

    void exec(String sqlText, [List<Object?> params = const <Object?>[]]) =>
        raw.execute(sqlText, params);

    exec(
      'INSERT INTO worlds(id, title, premise, extra, created_at, updated_at) '
      "VALUES('w1', '雾港', '雨夜码头', '{\"oldExtra\":true}', 1700000000000, 1700000001000)",
    );
    exec(
      'INSERT INTO characters(id, world_id, name, persona, extra, aliases, importance) '
      "VALUES('c1', 'w1', '林合', '寡言警探', '{\"cardExt\":{\"k\":1},\"raw\":\"保留\"}', '[\"阿合\"]', 4)",
    );
    exec(
      "INSERT INTO personas(id, world_id, name, description) VALUES('p1', 'w1', '我', '外来者')",
    );
    exec(
      'INSERT INTO providers(id, name, kind, base_url, secret_ref, timeout_ms, created_at, updated_at) '
      "VALUES('prov1', '接口', 'openAiCompatible', 'https://example.invalid/v1', 'sec-ref', 120000, 1, 1)",
    );
    exec(
      'INSERT INTO stories(id, world_id, title, persona_id, active_branch_id, settings, created_at, updated_at) '
      "VALUES('s1', 'w1', '第三个雨夜', 'p1', 'b1', "
      '\'{"temperature":0.8,"customOld":"keep"}\', 1700000000000, 1700000002000)',
    );
    exec(
      'INSERT INTO branches(id, story_id, name, head_version, head_message_id, is_main, created_at) '
      "VALUES('b1', 's1', '主线', 2, 'm2', 1, 1700000000000)",
    );
    exec(
      'INSERT INTO branches(id, story_id, name, parent_branch_id, head_version, is_main, created_at) '
      "VALUES('b2', 's1', '支线', 'b1', 1, 0, 1700000000100)",
    );
    exec(
      'INSERT INTO state_snapshots(id, story_id, branch_id, version, seq, revision, state_json, reason, created_at) '
      'VALUES(\'snap1\', \'s1\', \'b1\', 1, 1, 1, \'{"revision":1,"root":{"scene":{"location":"码头"}}}\', \'turn\', 1700000000500)',
    );
    exec(
      'INSERT INTO state_snapshots(id, story_id, branch_id, version, seq, revision, state_json, reason, created_at) '
      'VALUES(\'snap2\', \'s1\', \'b1\', 0, 2, 2, \'{"revision":2,"root":{"scene":{"location":"仓库"}}}\', \'swipe-candidate\', 1700000000600)',
    );
    exec(
      'INSERT INTO state_patches(id, story_id, branch_id, ops_json, created_at) '
      "VALUES('patch1', 's1', 'b1', '{\"ops\":[]}', 1700000000500)",
    );
    exec(
      'INSERT INTO turns(id, story_id, branch_id, base_version, status, created_at, updated_at) '
      "VALUES('t1', 's1', 'b1', 0, 'committed', 1700000000400, 1700000000600)",
    );

    const String segM1 =
        '[{"kind":"narration","text":"林合抬眼"},{"kind":"dialogue","text":"你好","speakerName":"林合"}]';
    const String segM2 = '[{"kind":"dialogue","text":"你好","speakerName":"林合","speakerId":"c1"}]';
    const String segM3 = '[{"kind":"narration","text":"雨落在铁皮棚上。"}]';
    exec(
      'INSERT INTO messages(id, story_id, branch_id, seq, role, kind, content, character_id, version, '
      'turn_id, meta, segments, active_swipe_index, reasoning, created_at) '
      "VALUES('m1', 's1', 'b1', 1, 'user', 'text', '林合：「你好」', NULL, 0, NULL, "
      "'{\"legacy\":true,\"note\":\"原meta\"}', ?, 0, '', 1700000001000)",
      <Object?>[segM1],
    );
    exec(
      'INSERT INTO messages(id, story_id, branch_id, seq, role, kind, content, character_id, version, '
      'turn_id, meta, segments, active_swipe_index, reasoning, created_at) '
      "VALUES('m2', 's1', 'b1', 2, 'character', 'text', '林合：「你好」', 'c1', 1, 't1', "
      "'{\"keep\":\"yes\",\"n\":7}', ?, 0, '模型思考过程', 1700000002000)",
      <Object?>[segM2],
    );
    exec(
      'INSERT INTO messages(id, story_id, branch_id, seq, role, kind, content, meta, segments, reasoning, created_at) '
      "VALUES('m3', 's1', 'b1', 3, 'narrator', 'text', '雨落在铁皮棚上。', '{\"m\":3}', ?, 'r3', 1700000003000)",
      <Object?>[segM3],
    );

    exec(
      'INSERT INTO message_swipes(id, message_id, branch_id, swipe_index, content, segments, reasoning, '
      'state_patch_id, state_snapshot_id, turn_id, created_at) '
      "VALUES('sw0', 'm2', 'b1', 0, '林合：「你好」', ?, '模型思考过程', 'patch1', 'snap1', 't1', 1700000002100)",
      <Object?>[segM2],
    );
    exec(
      'INSERT INTO message_swipes(id, message_id, branch_id, swipe_index, content, segments, reasoning, '
      'state_snapshot_id, turn_id, created_at) '
      "VALUES('sw1', 'm2', 'b1', 1, '林合：「别走」', '[{\"kind\":\"dialogue\",\"text\":\"别走\",\"speakerName\":\"林合\"}]', '', 'snap2', 't1', 1700000002200)",
    );
    exec(
      'INSERT INTO presets(id, story_id, name, blocks, enabled, is_default, created_at, updated_at) '
      "VALUES('pr1', 's1', '故事非默认预设', '[{\"identifier\":\"main\",\"name\":\"Main\"}]', 1, 0, 10, 20)",
    );
    exec(
      'INSERT INTO presets(id, story_id, name, is_default, created_at, updated_at) '
      "VALUES('pr0', NULL, '全局预设', 0, 11, 21)",
    );
    exec(
      'INSERT INTO lore_entries(id, world_id, title, content, keys, case_sensitive, insertion_order, '
      'selective, selective_logic, match_whole_words) '
      "VALUES('l1', 'w1', '雾港', '港口常年下雨', '[\"雾港\"]', 1, 42, 1, 2, 1)",
    );
    exec(
      'INSERT INTO regex_rules(id, story_id, name, pattern, replacement, stage, enabled, order_no, created_at) '
      "VALUES('r1', 's1', '旧正则', 'foo', 'bar', 'output', 1, 5, 30)",
    );
    exec(
      'INSERT INTO memory_records(id, story_id, branch_id, layer, content, importance, created_at, scope) '
      "VALUES('mem1', 's1', 'b1', 'scene', '林合在码头等过一夜', 4, 1700000004000, 'story')",
    );
    exec(
      'INSERT INTO provider_grants(story_id, provider_id, category, allowed, updated_at) '
      "VALUES('s1', 'prov1', 'text', 1, 1700000004000)",
    );

    // bookmarks 表若存在也写入一行（当前 kMigrations 未建该表，做存在性核对）。
    final bool hasBookmarks = raw
        .select(
          "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'bookmarks'",
        )
        .isNotEmpty;
    if (hasBookmarks) {
      final List<String> cols = raw
          .select('PRAGMA table_info(bookmarks)')
          .map((sql.Row r) => r['name']! as String)
          .toList();
      if (cols.contains('id') && cols.contains('story_id')) {
        exec("INSERT INTO bookmarks(id, story_id) VALUES('bm1', 's1')");
      }
    }

    raw.execute('PRAGMA foreign_key_check');
    expect(_queryRaw(raw, 'PRAGMA foreign_key_check'), isEmpty, reason: 'fixture 外键必须自洽');
    return path;
  } finally {
    raw.dispose();
  }
}

void _expectOldSnapshotUnchanged(
    AppDatabase db, Map<String, ({List<String> columns, List<Map<String, Object?>> rows})> before) {
  for (final MapEntry<String, ({List<String> columns, List<Map<String, Object?>> rows})> entry
      in before.entries) {
    final String table = entry.key;
    final Set<String> nowCols = _columnsApp(db, table);
    for (final String col in entry.value.columns) {
      expect(nowCols, contains(col), reason: '$table.$col 旧列不能在迁移后消失');
    }
    final List<Map<String, Object?>> afterRows = db
        .query('SELECT * FROM "$table" ORDER BY rowid')
        .map((Map<String, Object?> row) =>
            <String, Object?>{for (final String c in entry.value.columns) c: row[c]})
        .toList(growable: false);
    if (table == 'app_meta') {
      // AppDatabase.open 的 _ensureFts 会在迁移外写入 fts_tokenizer 键；只要求
      // 迁移前已有的 app_meta 行原值保留。
      for (final Map<String, Object?> beforeRow in entry.value.rows) {
        expect(afterRows.any((Map<String, Object?> r) => jsonEquals(r, beforeRow)), isTrue,
            reason: 'app_meta 迁移前已有的键值不得改变');
      }
      continue;
    }
    expect(afterRows, equals(entry.value.rows), reason: '$table 旧列旧行值必须逐值不变');
  }
}

void _expectV11Structures(AppDatabase db) {
  const Map<String, List<String>> expectedNewColumns = <String, List<String>>{
    'presets': <String>[
      'prompt_order',
      'prompt_order_groups',
      'sampling_json',
      'raw_extensions',
      'source',
      'revision'
    ],
    'message_swipes': <String>['patch_id', 'state_snapshot_seq', 'meta'],
    'turns': <String>['beat_id', 'directive_note', 'meta', 'state_before_snapshot_id'],
    'characters': <String>['card_json'],
    'providers': <String>['stream_idle_timeout_ms'],
    'regex_rules': <String>[
      'placement',
      'prompt_only',
      'display_only',
      'min_depth',
      'max_depth',
      'run_on_edit',
      'substitute_regex',
      'source_json',
    ],
    'lore_entries': <String>['use_regex', 'injection_role', 'budget_protected'],
  };
  expectedNewColumns.forEach((String table, List<String> cols) {
    expect(_columnsApp(db, table), containsAll(cols), reason: '$table 缺 v11 新列');
  });

  const List<String> newTables = <String>[
    'turn_beats',
    'turn_beat_items',
    'progress_events',
    'branch_variables',
    'branch_variable_snapshots',
    'edit_undo_snapshots',
    'banned_phrases',
    'turn_post_commit_tasks',
    'fact_candidates',
    'outline_suggestions',
  ];
  final Set<String> tables = db
      .query("SELECT name FROM sqlite_master WHERE type = 'table'")
      .map((Map<String, Object?> r) => r['name']! as String)
      .toSet();
  for (final String t in newTables) {
    expect(tables, contains(t), reason: '缺新表 $t');
  }

  // 关键新表列核对
  expect(
      _columnsApp(db, 'turn_beats'),
      containsAll(<String>[
        'id',
        'story_id',
        'branch_id',
        'user_message_id',
        'base_version',
        'status',
        'plan_json',
        'last_error_kind',
        'last_error_message',
        'created_at',
        'updated_at',
      ]));
  expect(
      _columnsApp(db, 'turn_beat_items'),
      containsAll(<String>[
        'id',
        'beat_id',
        'position',
        'speaker_character_id',
        'speaker_name',
        'status',
        'turn_id',
        'message_id',
        'failure_message',
        'updated_at',
      ]));
  expect(
      _columnsApp(db, 'progress_events'),
      containsAll(<String>[
        'id',
        'story_id',
        'branch_id',
        'seq_anchor',
        'version_anchor',
        'turn_id',
        'kind',
        'payload_json',
        'inverse_json',
        'created_at',
      ]));
  expect(
      _columnsApp(db, 'branch_variables'),
      containsAll(<String>[
        'branch_id',
        'name',
        'value_json',
        'updated_at',
      ]));
  expect(
      _columnsApp(db, 'branch_variable_snapshots'),
      containsAll(<String>[
        'id',
        'branch_id',
        'seq_anchor',
        'version_anchor',
        'turn_id',
        'variables_json',
        'created_at',
      ]));
  expect(
      _columnsApp(db, 'edit_undo_snapshots'),
      containsAll(<String>[
        'id',
        'branch_id',
        'created_at',
        'summary',
        'payload_json',
      ]));
  expect(
      _columnsApp(db, 'banned_phrases'),
      containsAll(<String>[
        'id',
        'scope',
        'scope_id',
        'story_id',
        'phrase',
        'note',
        'enabled',
        'created_at',
      ]));
  expect(
      _columnsApp(db, 'turn_post_commit_tasks'),
      containsAll(<String>[
        'turn_id',
        'task_kind',
        'status',
        'attempts',
        'last_error',
        'updated_at',
      ]));
  expect(
      _columnsApp(db, 'fact_candidates'),
      containsAll(<String>[
        'id',
        'story_id',
        'branch_id',
        'turn_id',
        'anchor_seq',
        'memory_id',
        'statement',
        'proposed_ops_json',
        'status',
        'created_at',
      ]));
  expect(
      _columnsApp(db, 'outline_suggestions'),
      containsAll(<String>[
        'id',
        'story_id',
        'branch_id',
        'turn_id',
        'payload_json',
        'status',
        'created_at',
        'resolved_at',
      ]));
}

void main() {
  late Directory tempDir;
  setUp(() => tempDir = Directory.systemTemp.createTempSync('aster_schema_v11_'));
  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('v11 migration 名称与语句前缀严格限定为三类加法 DDL', () {
    final Migration v11 = kMigrations.singleWhere((Migration m) => m.version == 11);
    expect(v11.name, 'ux_rp_overhaul_v11');
    expect(kSchemaVersion, 11);
    expect(v11.statements, isNotEmpty);
    for (final String rawStmt in v11.statements) {
      final String s = rawStmt.trim();
      final bool allowed = s.startsWith('CREATE TABLE') ||
          s.startsWith('CREATE INDEX') ||
          s.startsWith('CREATE UNIQUE INDEX') ||
          RegExp(r'^ALTER\s+TABLE\s+\S+\s+ADD\s+COLUMN\s+', caseSensitive: false).hasMatch(s);
      expect(allowed, isTrue, reason: 'v11 不允许非三类前缀语句: $s');
      expect(
        RegExp(r'^\s*(UPDATE|INSERT|DELETE|DROP|REPLACE)\b', caseSensitive: false).hasMatch(s),
        isFalse,
        reason: 'v11 禁止数据改写语句: $s',
      );
      if (s.toUpperCase().startsWith('ALTER TABLE')) {
        expect(s.toUpperCase(), isNot(contains(' RENAME ')), reason: 'v11 禁止 RENAME: $s');
      }
    }
  });

  test('全新 inMemory 安装直接具备全部 v11 表与列', () {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    expect(db.schemaVersion, kSchemaVersion);
    expect(db.db.userVersion, 11);
    _expectV11Structures(db);
  });

  test('v10 真实文件库升级 v11：旧表旧列零改动、默认新值正确、检查通过', () {
    final String path = _createV10Database('${tempDir.path}/v10_to_v11.db');
    final sql.Database raw = sql.sqlite3.open(path);
    final Map<String, ({List<String> columns, List<Map<String, Object?>> rows})> before;
    try {
      before = _snapshotV10(raw);
    } finally {
      raw.dispose();
    }

    final AppDatabase db = AppDatabase.open(path);
    addTearDown(db.close);
    expect(db.schemaVersion, 11);
    expect(db.db.userVersion, 11);
    expect(kSchemaVersion, 11);

    expect(db.query('PRAGMA integrity_check').map((r) => r.values.first).toList(), <Object?>['ok']);
    expect(db.query('PRAGMA foreign_key_check'), isEmpty);

    _expectOldSnapshotUnchanged(db, before);
    _expectV11Structures(db);

    // 迁移默认值核对
    final Map<String, Object?> preset = db.queryOne("SELECT * FROM presets WHERE id = 'pr1'")!;
    expect(preset['prompt_order'], '[]');
    expect(preset['prompt_order_groups'], '{}');
    expect(preset['sampling_json'], '{}');
    expect(preset['raw_extensions'], '{}');
    expect(preset['source'], 'manual');
    expect(preset['revision'], 1);
    expect(preset['is_default'], 0);

    final Map<String, Object?> lore = db.queryOne("SELECT * FROM lore_entries WHERE id = 'l1'")!;
    expect(lore['use_regex'], 0);
    expect(lore['injection_role'], 'system');
    expect(lore['budget_protected'], 0);
    expect(lore['insertion_order'], 42);
    expect(lore['case_sensitive'], 1);

    final Map<String, Object?> regex = db.queryOne("SELECT * FROM regex_rules WHERE id = 'r1'")!;
    expect(regex['placement'], '');
    expect(regex['prompt_only'], 0);
    expect(regex['min_depth'], isNull);
    expect(regex['max_depth'], isNull);
    expect(regex['substitute_regex'], 0);

    final Map<String, Object?> provider =
        db.queryOne("SELECT * FROM providers WHERE id = 'prov1'")!;
    expect(provider['stream_idle_timeout_ms'], 60000);

    // 老行 content/meta/segments 未改，rawProseAvailable 为 false。
    final Message oldM2 = Message.fromRow(db.queryOne("SELECT * FROM messages WHERE id = 'm2'")!);
    expect(oldM2.content, '林合：「你好」');
    expect(oldM2.meta['keep'], 'yes');
    expect(oldM2.segments, hasLength(1));
    expect(oldM2.rawProseAvailable, isFalse);

    // editContent 重算非空 segments 且保留 meta，不清空。
    final MessageDao messageDao = MessageDao(db);
    db.write(() {
      messageDao.editContent(
        oldM2,
        '林合：「我改写了这句」',
        revision: MessageRevision(
          id: 'rev-new-1',
          messageId: 'm2',
          content: oldM2.content,
          createdAt: _t0,
        ),
      );
    });
    final Message edited = messageDao.byId('m2')!;
    expect(edited.content, '林合：「我改写了这句」');
    expect(edited.segments, isNotEmpty, reason: 'editContent 不得把 segments 清成空数组');
    expect(edited.meta['keep'], 'yes', reason: '未传 meta 时保留原 meta');
    expect(edited.rawProseAvailable, isFalse);

    // 新写入带 meta.rawProseAvailable=true 的 Message / MessageSwipe 返回 true。
    messageDao.insert(Message(
      id: 'm-new',
      storyId: 's1',
      branchId: 'b1',
      seq: 4,
      role: MessageRole.narrator,
      content: '<seg kind="narration">全新原文</seg>',
      meta: <String, Object?>{'rawProseAvailable': true},
      segments: const <NarrativeSegment>[NarrativeSegment.narration('全新原文')],
      createdAt: _t0,
    ));
    expect(messageDao.byId('m-new')!.rawProseAvailable, isTrue);
    expect(messageDao.byId('m-new')!.metaWithRawProseFlag(false)['rawProseAvailable'], isFalse);

    final SwipeDao swipeDao = SwipeDao(db);
    swipeDao.insert(MessageSwipe(
      id: 'sw-new',
      messageId: 'm-new',
      branchId: 'b1',
      swipeIndex: 1,
      content: '新候选原文',
      patchId: 'patch-x',
      statePatchId: 'state-patch-x',
      stateSnapshotSeq: 9,
      meta: const <String, Object?>{'rawProseAvailable': true},
      createdAt: _t0,
    ));
    final MessageSwipe loadedSwipe = swipeDao.byId('sw-new')!;
    expect(loadedSwipe.rawProseAvailable, isTrue);
    expect(loadedSwipe.effectivePatchId, 'patch-x');
    expect(loadedSwipe.stateSnapshotSeq, 9);
    expect(swipeDao.byId('sw0')!.effectivePatchId, 'patch1');
    expect(swipeDao.byId('sw1')!.effectivePatchId, isNull);
  });

  test('恢复 v10 数据库文件后重新 AppDatabase.open 自动升级且数据完整', () {
    final String path = _createV10Database('${tempDir.path}/restore_src.db');
    final List<int> v10Bytes = File(path).readAsBytesSync();
    final String backupCopy = '${tempDir.path}/restore_v10_copy.db';
    File(backupCopy).writeAsBytesSync(v10Bytes, flush: true);

    final sql.Database raw = sql.sqlite3.open(backupCopy);
    late final Map<String, ({List<String> columns, List<Map<String, Object?>> rows})> before;
    try {
      before = _snapshotV10(raw);
    } finally {
      raw.dispose();
    }

    // 第一次打开：升到 v11。
    AppDatabase first = AppDatabase.open(backupCopy);
    expect(first.schemaVersion, 11);
    first.close();

    // 模拟用户恢复 v10 备份文件覆盖当前库（清理 WAL/SHM 后写回 v10 文件字节）。
    for (final String suffix in <String>['', '-wal', '-shm']) {
      final File f = File('$backupCopy$suffix');
      if (f.existsSync()) f.deleteSync();
    }
    File(backupCopy).writeAsBytesSync(v10Bytes, flush: true);

    first = AppDatabase.open(backupCopy);
    addTearDown(first.close);
    expect(first.schemaVersion, 11);
    expect(first.db.userVersion, 11);
    expect(
        first.query('PRAGMA integrity_check').map((r) => r.values.first).toList(), <Object?>['ok']);
    expect(first.query('PRAGMA foreign_key_check'), isEmpty);
    _expectOldSnapshotUnchanged(first, before);
    _expectV11Structures(first);
  });

  test('新 DAO：Beat 续跑/取消、Progress 变量与快照/撤销裁剪、Auxiliary 幂等任务', () {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final WorldDao worlds = WorldDao(db);
    final StoryDao stories = StoryDao(db);
    worlds.upsert(World(
      id: 'w1',
      title: 'w',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: _t0,
      updatedAt: _t0,
    ));
    stories.create(
      Story(id: 's1', worldId: 'w1', title: 's', personaId: '', createdAt: _t0, updatedAt: _t0),
      Branch(id: 'b1', storyId: 's1', name: '主线', isMain: true, createdAt: _t0),
    );

    final BeatDao beats = BeatDao(db);
    final TurnBeat beat = TurnBeat(
      id: 'beat1',
      storyId: 's1',
      branchId: 'b1',
      userMessageId: null,
      baseVersion: 1,
      status: BeatStatus.running,
      planJson: '{"speakerIds":["c1","c2"]}',
      createdAt: _t0,
      updatedAt: _t0,
    );
    expect(beat.speakerIds, <String>['c1', 'c2']);
    beats.createBeat(beat, <TurnBeatItem>[
      TurnBeatItem(
          id: 'i0',
          beatId: 'beat1',
          position: 0,
          status: BeatStatus.committed,
          turnId: 't0',
          messageId: 'm0',
          updatedAt: _t0),
      TurnBeatItem(
          id: 'i1',
          beatId: 'beat1',
          position: 1,
          speakerCharacterId: 'c2',
          speakerName: '林合',
          status: BeatStatus.generating,
          turnId: 't1',
          updatedAt: _t0),
      TurnBeatItem(
          id: 'i2', beatId: 'beat1', position: 2, status: BeatStatus.pending, updatedAt: _t0),
    ]);
    expect(beats.byId('beat1')!.speakerIds, <String>['c1', 'c2']);
    expect(beats.items('beat1').map((i) => i.position), <int>[0, 1, 2]);
    expect(beats.latestForBranch('b1')?.id, 'beat1');
    expect(beats.latestResumable('b1')?.id, 'beat1');

    beats.cancelUnfinished('beat1', _t0.add(const Duration(minutes: 1)));
    final List<TurnBeatItem> items = beats.items('beat1');
    expect(items[0].status, BeatStatus.committed);
    expect(items[1].status, BeatStatus.cancelled);
    expect(items[1].turnId, 't1', reason: 'cancelUnfinished 不得动 turn_id');
    expect(items[2].status, BeatStatus.cancelled);
    expect(beats.latestResumable('b1'), isNull);

    beats.updateBeat(beat.copyWith(
        status: BeatStatus.failed, lastErrorKind: 'network', lastErrorMessage: 'boom'));
    expect(beats.byId('beat1')!.lastErrorKind, 'network');
    beats.updateBeat(beat.copyWith(status: BeatStatus.failed).copyWith(clearError: true));
    expect(beats.byId('beat1')!.lastErrorKind, isNull);

    final ProgressDao progress = ProgressDao(db);
    progress.writeVariables('b1', <String, Object?>{'hp': 10, 'flag': true}, _t0);
    expect(progress.variables('b1'), <String, Object?>{'hp': 10, 'flag': true});
    progress.saveVariableSnapshot(id: 'vs1', branchId: 'b1', seqAnchor: 5, createdAt: _t0);
    progress.writeVariables('b1', <String, Object?>{'hp': 3}, _t0);
    expect(progress.variableSnapshotAt('b1', 5), <String, Object?>{'hp': 10, 'flag': true});
    expect(progress.variableSnapshotAt('b1', 4), isNull);

    progress.recordEvent(
        id: 'e1',
        storyId: 's1',
        branchId: 'b1',
        seqAnchor: 3,
        kind: 'var',
        payload: <String, Object?>{'k': 1},
        createdAt: _t0);
    progress.recordEvent(
        id: 'e2',
        storyId: 's1',
        branchId: 'b1',
        seqAnchor: 5,
        kind: 'item',
        payload: <String, Object?>{'k': 2},
        inverse: <String, Object?>{'old': 1},
        turnId: 't1',
        createdAt: _t0);
    expect(progress.eventsAfter('b1', 3).map((e) => e['id']), <String>['e2']);
    expect(progress.eventsAfter('b1', 0, kind: 'var').map((e) => e['id']), <String>['e1']);
    expect(
        progress.eventsAfter('b1', 0, turnId: 't1').single['inverse'], <String, Object?>{'old': 1});
    progress.deleteEventsFrom('b1', 4);
    expect(progress.eventsAfter('b1', 0).map((e) => e['id']), <String>['e1'],
        reason: 'deleteEventsFrom 只删除 seq_anchor >= 参数的事件');
    progress.deleteEventsFrom('b1', 3);
    expect(progress.eventsAfter('b1', 0), isEmpty);

    for (int i = 0; i < 23; i += 1) {
      progress.saveEditUndo(
        id: 'u$i',
        branchId: 'b1',
        summary: 's$i',
        payload: <String, Object?>{'i': i},
        createdAt: _t0.add(Duration(seconds: i)),
      );
    }
    expect(db.scalarInt("SELECT COUNT(*) FROM edit_undo_snapshots WHERE branch_id = 'b1'"), 20);
    final Map<String, Object?>? latestUndo = progress.latestEditUndo('b1');
    expect(latestUndo?['id'], 'u22');
    expect(latestUndo?['payload'], <String, Object?>{'i': 22});
    progress.deleteEditUndo('u22');
    expect(progress.latestEditUndo('b1')?['id'], 'u21');

    final AuxiliaryDao aux = AuxiliaryDao(db);
    final DateTime now = _t0;
    expect(aux.postCommitTask('turn1', 'memory'), isNull);
    expect(aux.claimPostCommitTask('turn1', 'memory', now), isTrue);
    expect(aux.postCommitTask('turn1', 'memory')?['attempts'], 1);
    expect(aux.claimPostCommitTask('turn1', 'memory', now), isFalse, reason: 'running 中不可重复 claim');
    // 超过 10 分钟的 stale running 可接管
    expect(
        aux.claimPostCommitTask('turn1', 'memory', now.add(const Duration(minutes: 11))), isTrue);
    expect(aux.postCommitTask('turn1', 'memory')?['attempts'], 2);
    aux.completePostCommitTask('turn1', 'memory', 'failed', now, 'err');
    expect(aux.claimPostCommitTask('turn1', 'memory', now), isTrue, reason: 'failed 可重新 claim');
    aux.completePostCommitTask('turn1', 'memory', 'done', now);
    expect(aux.claimPostCommitTask('turn1', 'memory', now), isFalse, reason: 'done 不可再 claim');
    expect(aux.claimPostCommitTask('beat1', 'summary', now), isTrue);
    expect(aux.resetRunningTasks(), greaterThanOrEqualTo(1));
    expect(aux.postCommitTask('beat1', 'summary')?['status'], 'pending');
    expect(aux.postCommitTasksFor('turn1'), hasLength(1));

    aux.insertBannedPhrase(
        id: 'bp1',
        scope: 'story',
        scopeId: 's1',
        storyId: 's1',
        phrase: '不由得',
        note: '套话',
        createdAt: _t0);
    aux.insertBannedPhrase(id: 'bp2', scope: 'global', scopeId: '', phrase: '全球套话', createdAt: _t0);
    expect(aux.bannedPhrases(scope: 'story', scopeId: 's1'), hasLength(1));
    aux.setBannedPhraseEnabled('bp1', false);
    expect(aux.bannedPhrases(scope: 'story', scopeId: 's1'), isEmpty);
    expect(aux.bannedPhrases(scope: 'story', scopeId: 's1', enabledOnly: false), hasLength(1));
    aux.deleteBannedPhrase('bp1');
    expect(aux.bannedPhrases(enabledOnly: false), hasLength(1)); // global row left

    // deleteCascade / deleteBranch 清理无 FK 的 aux 行与新表行
    aux.claimPostCommitTask('turn-b1', 'memory', now);
    db.db.execute(
      'INSERT INTO turns(id, story_id, branch_id, base_version, status, created_at, updated_at) '
      "VALUES('turn-b1', 's1', 'b1', 0, 'committed', 1, 1)",
    );
    aux.claimPostCommitTask('turn-b1', 'memory', now);
    db.db.execute(
      "INSERT INTO progress_events(id, story_id, branch_id, kind, created_at) VALUES('pe1', 's1', 'b1', 'k', 1)",
    );
    stories.deleteCascade('s1');
    expect(db.scalarInt("SELECT COUNT(*) FROM progress_events WHERE story_id = 's1'"), 0);
    expect(
        db.scalarInt("SELECT COUNT(*) FROM turn_post_commit_tasks WHERE turn_id = 'turn-b1'"), 0);
  });
}
