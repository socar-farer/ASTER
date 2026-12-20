// 不变式（schema v2 迁移必须是「加法」而非「破坏」）：
// 1. 老库（user_version=1）重新打开后旧数据一行不丢，新增列都拿到正确的默认值；
// 2. 迁移新增的 message_swipes / presets 表可用，索引与列名符合 DAO 的假设；
// 3. user_version 恰好推进到 2，重复 migrate() 幂等（不抛、不重复加列）；
// 4. 迁移完成后消息仍会进 FTS，搜索能力不因迁移回退。
import 'dart:io';

import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/schema.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

/// 按 v1 的 DDL 造一个「线上老库」，并写入迁移前就存在的五行数据。
/// 只执行 `kMigrations` 中 version == 1 的语句，绝不借助 AppDatabase（那会直接迁到最新版）。
String _createV1Database(Directory dir) {
  final String path = '${dir.path}${Platform.pathSeparator}v1.db';
  final Database raw = sqlite3.open(path);
  try {
    final Migration v1 = kMigrations.firstWhere((Migration m) => m.version == 1);
    for (final String statement in v1.statements) {
      raw.execute(statement);
    }
    raw.execute('PRAGMA user_version = 1');
    raw.execute(
      'INSERT INTO worlds(id, title, premise, setting, rules, tone, created_at, updated_at) '
      "VALUES('world-1', '雾港', '雨夜的码头', '1927 年的港城', '没有超自然力量', '冷静克制', 1, 1)",
    );
    raw.execute(
      'INSERT INTO stories(id, world_id, title, created_at, updated_at) '
      "VALUES('story-1', 'world-1', '第三个雨夜', 1, 1)",
    );
    raw.execute(
      "INSERT INTO branches(id, story_id, name, created_at) VALUES('branch-1', 'story-1', '主线', 1)",
    );
    raw.execute(
      'INSERT INTO messages(id, story_id, branch_id, seq, role, content, created_at) '
      "VALUES('message-1', 'story-1', 'branch-1', 1, 'user', '码头边的灯还亮着。', 1)",
    );
    raw.execute("INSERT INTO characters(id, world_id, name) VALUES('character-1', 'world-1', '林合')");
    raw.execute(
      'INSERT INTO lore_entries(id, world_id, title, content) '
      "VALUES('lore-1', 'world-1', '码头', '雾里能看见码头边的灯')",
    );
  } finally {
    raw.dispose();
  }
  return path;
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('aster_schema_v2_');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('v1 老库打开即迁移到最新版：旧行保留、新列默认值正确、user_version 前进', () {
    final String path = _createV1Database(tempDir);
    final AppDatabase db = AppDatabase.open(path);
    addTearDown(db.close);

    expect(db.schemaVersion, kSchemaVersion, reason: '打开老库后必须停在最新 schema 版本，否则后续 DAO 会读到缺列的表');
    expect(db.db.userVersion, kSchemaVersion, reason: '磁盘上的 PRAGMA user_version 也必须同步推进，重启后才能跳过迁移');

    final Map<String, Object?> world =
        db.queryOne('SELECT title, premise FROM worlds WHERE id = ?', <Object?>['world-1'])!;
    expect(world['title'], '雾港', reason: '迁移不能重建表，老世界的数据必须原样保留');
    expect(world['premise'], '雨夜的码头', reason: '迁移前写入的字段不能丢失');

    final Map<String, Object?> story =
        db.queryOne('SELECT title FROM stories WHERE id = ?', <Object?>['story-1'])!;
    expect(story['title'], '第三个雨夜', reason: '故事行必须存活，级联删除不能被误触');

    final Map<String, Object?> message = db.queryOne(
      'SELECT content, segments, active_swipe_index, reasoning FROM messages WHERE id = ?',
      <Object?>['message-1'],
    )!;
    expect(message['content'], '码头边的灯还亮着。', reason: '消息正文是用户资产，迁移绝不能改写');
    expect(message['segments'], '[]', reason: 'v1 消息没有段落结构，迁移后必须是空数组而不是 NULL');
    expect(message['active_swipe_index'], 0, reason: '老消息默认激活第 0 个候选版本');
    expect(message['reasoning'], '', reason: 'v1 没有思维链正文，迁移后默认空串');

    final Map<String, Object?> character =
        db.queryOne('SELECT speech_examples, theme_color FROM characters WHERE id = ?',
            <Object?>['character-1'])!;
    expect(character['speech_examples'], '[]', reason: '角色口癖示例缺失时应是空数组，避免 JSON 解析崩');
    expect(character['theme_color'], isNull, reason: '主题色是可选列，老角色没有颜色，必须是 NULL 而不是 0');

    final Map<String, Object?> lore = db.queryOne(
      'SELECT probability, secondary_keys, position, depth, recursive FROM lore_entries WHERE id = ?',
      <Object?>['lore-1'],
    )!;
    expect(lore['probability'], 100, reason: '老条目必须保持 100% 触发率，不能因迁移被调低');
    expect(lore['secondary_keys'], '[]', reason: '次要关键词默认空数组');
    expect(lore['position'], 'after', reason: '默认插入位置应为 after');
    expect(lore['depth'], 4, reason: '默认扫描深度应为 4');
    expect(lore['recursive'], 1, reason: '默认允许递归激活');
  });

  test('迁移新增的 message_swipes / presets 表存在且可正常读写', () {
    final String path = _createV1Database(tempDir);
    final AppDatabase db = AppDatabase.open(path);
    addTearDown(db.close);

    final List<Map<String, Object?>> tables = db.query(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('message_swipes', 'presets')",
    );
    expect(tables.map((Map<String, Object?> r) => r['name']).toSet(),
        <Object?>{'message_swipes', 'presets'}, reason: '两张新表是 swipe 与预设功能的基础，必须被建出来');

    db.db.execute(
      'INSERT INTO message_swipes(id, message_id, branch_id, swipe_index, content, created_at) '
      "VALUES('swipe-1', 'message-1', 'branch-1', 0, '另一个版本', 2)",
    );
    expect(
      db.scalarInt('SELECT count(*) FROM message_swipes WHERE message_id = ?', <Object?>['message-1']),
      1,
      reason: '新表必须能接受老消息作为外键目标，否则 swipe 无法为老对话补候选版本',
    );

    db.db.execute(
      "INSERT INTO presets(id, name, created_at, updated_at) VALUES('preset-1', '冷静叙事', 2, 2)",
    );
    final Map<String, Object?> preset =
        db.queryOne('SELECT name, enabled, is_default FROM presets WHERE id = ?', <Object?>['preset-1'])!;
    expect(preset['name'], '冷静叙事', reason: '预设表必须可写并可读回');
    expect(preset['enabled'], 1, reason: '新预设默认启用');
    expect(preset['is_default'], 0, reason: '新预设默认不是默认预设');

    expect(
      db.scalarInt('SELECT count(*) FROM sqlite_master WHERE type = ? AND name = ?',
          <Object?>['index', 'idx_swipes_slot']),
      1,
      reason: '同一消息的槽位唯一索引必须存在，否则并发生成会写出重复 slot',
    );
  });

  test('重复 migrate() 幂等：不抛错、不重复加列、数据不变', () {
    final String path = _createV1Database(tempDir);
    final AppDatabase db = AppDatabase.open(path);
    addTearDown(db.close);

    final int columnsBefore = db.query('PRAGMA table_info(messages)').length;
    final int messagesBefore = db.scalarInt('SELECT count(*) FROM messages');

    db.migrate();
    db.migrate();

    expect(db.query('PRAGMA table_info(messages)').length, columnsBefore,
        reason: '重复执行迁移不能把同一列加两遍（SQLite 会直接报 duplicate column）');
    expect(db.scalarInt('SELECT count(*) FROM messages'), messagesBefore,
        reason: '迁移是纯 DDL，绝不能清洗或复制业务数据');
    expect(db.db.userVersion, kSchemaVersion, reason: '幂等执行后版本号仍应是最新版本');
  });

  test('迁移后新消息仍进入 FTS，中文三字以上词可被检索', () {
    final String path = _createV1Database(tempDir);
    final AppDatabase db = AppDatabase.open(path);
    addTearDown(db.close);

    db.db.execute(
      'INSERT INTO messages(id, story_id, branch_id, seq, role, content, created_at) '
      "VALUES('message-2', 'story-1', 'branch-1', 2, 'narrator', '雾里能看见码头边的灯', 3)",
    );

    final List<Map<String, Object?>> hits = db.db.select(
      'SELECT message_id FROM messages_fts WHERE messages_fts MATCH ?',
      <Object?>['码头边'],
    );
    expect(hits.map((Map<String, Object?> r) => r['message_id']), contains('message-2'),
        reason: '迁移后必须重建 FTS 与触发器，否则 0.2.0 的搜索会对新消息失灵');
  });
}
