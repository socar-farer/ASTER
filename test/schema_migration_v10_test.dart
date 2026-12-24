// schema v10 纯加法迁移：v9 旧库升级不丢数据，新表/新列默认值正确。
import 'dart:io';

import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/schema.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

String _createV9Database(Directory dir) {
  final String path = '${dir.path}${Platform.pathSeparator}v9.db';
  final Database raw = sqlite3.open(path);
  try {
    for (final Migration m in kMigrations.where((Migration m) => m.version <= 9)) {
      for (final String statement in m.statements) {
        raw.execute(statement);
      }
    }
    raw.execute('PRAGMA user_version = 9');
    raw.execute(
      'INSERT INTO worlds(id, title, premise, setting, rules, tone, created_at, updated_at) '
      "VALUES('world-1', '雾港', '雨夜', '1927', '', '', 1, 1)",
    );
    raw.execute(
      'INSERT INTO stories(id, world_id, title, created_at, updated_at) '
      "VALUES('story-1', 'world-1', '第三个雨夜', 1, 1)",
    );
    raw.execute(
      "INSERT INTO branches(id, story_id, name, created_at) VALUES('branch-1', 'story-1', '主线', 1)",
    );
    raw.execute(
      "INSERT INTO outline_nodes(id, story_id, position, title, detail, status, created_at) "
      "VALUES('node-1', 'story-1', 0, '开端', '雨夜', 'pending', 1)",
    );
    raw.execute(
      "INSERT INTO turns(id, story_id, branch_id, base_version, status, created_at, updated_at) "
      "VALUES('turn-1', 'story-1', 'branch-1', 0, 'committed', 1, 1)",
    );
    raw.execute(
      "INSERT INTO characters(id, world_id, name) VALUES('c1', 'world-1', '林合')",
    );
  } finally {
    raw.dispose();
  }
  return path;
}

void main() {
  late Directory tempDir;
  setUp(() => tempDir = Directory.systemTemp.createTempSync('aster_schema_v10_'));
  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('v9 老库沿迁移链经过 v10 升到最新：旧行保留、v10 表/列存在且默认值正确', () {
    final String path = _createV9Database(tempDir);
    final AppDatabase db = AppDatabase.open(path);
    addTearDown(db.close);
    // AppDatabase.open 会连续执行 v10 及后续迁移；此处验证完整升级链包含 v10，
    // 且当前版本为最新 kSchemaVersion，v10 引入的结构与数据仍在。
    expect(db.schemaVersion, kSchemaVersion);
    expect(db.db.userVersion, kSchemaVersion);

    Set<String> columns(String table) => db
        .query('PRAGMA table_info($table)')
        .map<String>((Map<String, Object?> r) => r['name']! as String)
        .toSet();
    expect(
        columns('character_proposals'),
        containsAll(<String>[
          'id',
          'story_id',
          'branch_id',
          'turn_id',
          'message_id',
          'payload_json',
          'status',
          'character_id',
          'created_at',
          'resolved_at',
        ]));
    expect(columns('outline_nodes'), containsAll(<String>['world_ref', 'source']));
    expect(columns('turns'), containsAll(<String>['ttft_ms', 'total_ms']));

    final Map<String, Object?> node =
        db.queryOne('SELECT * FROM outline_nodes WHERE id = ?', <Object?>['node-1'])!;
    expect(node['title'], '开端');
    expect(node['world_ref'], '');
    expect(node['source'], 'manual');

    final Map<String, Object?> turn =
        db.queryOne('SELECT * FROM turns WHERE id = ?', <Object?>['turn-1'])!;
    expect(turn['status'], 'committed');
    expect(turn['ttft_ms'], 0);
    expect(turn['total_ms'], 0);

    final List<String> indexes = db
        .query("SELECT name FROM sqlite_master WHERE type = 'index'")
        .map<String>((Map<String, Object?> r) => r['name']! as String)
        .toList();
    expect(indexes, containsAll(<String>['idx_cast_proposals_story', 'idx_cast_proposals_turn']));

    // 新表可写，且 story 级联删除生效。
    db.db.execute(
      'INSERT INTO character_proposals(id, story_id, payload_json, created_at) '
      "VALUES('p1', 'story-1', '{}', 1)",
    );
    db.db.execute('DELETE FROM stories WHERE id = ?', <Object?>['story-1']);
    expect(
      db.scalarInt(
          'SELECT count(*) FROM character_proposals WHERE story_id = ?', <Object?>['story-1']),
      0,
    );
  });

  test('重复 migrate 幂等', () {
    final String path = _createV9Database(tempDir);
    final AppDatabase db = AppDatabase.open(path);
    addTearDown(db.close);
    expect(() => db.migrate(), returnsNormally);
    expect(db.schemaVersion, kSchemaVersion);
  });
}
