// 不变式（schema v3 迁移）：
// 1. 真实 v2 库打开后旧行一行不丢：记忆仍是故事私有、图片仍可按故事读；
// 2. 新增列有安全默认值（scope=story、identity_id=NULL、来源=自身故事）；
// 3. 旧图片按来源故事回填 world_id，不确定的保留为未分类；
// 4. 新表（共享记忆排除、继承开关、插件、绘图任务、艺术引用）可读写；
// 5. 重复 migrate() 幂等，user_version 停在最新版。
import 'dart:io';

import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/schema.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

String _createV2Database(Directory dir) {
  final String path = '${dir.path}${Platform.pathSeparator}v2.db';
  final Database raw = sqlite3.open(path);
  try {
    for (final Migration m in kMigrations.where((Migration m) => m.version <= 2)) {
      for (final String statement in m.statements) {
        raw.execute(statement);
      }
    }
    raw.execute('PRAGMA user_version = 2');
    raw.execute(
      'INSERT INTO worlds(id, title, created_at, updated_at) '
      "VALUES('world-1', '雾港', 1, 1)",
    );
    raw.execute(
      'INSERT INTO stories(id, world_id, title, created_at, updated_at) '
      "VALUES('story-1', 'world-1', '第三个雨夜', 1, 1)",
    );
    raw.execute(
      'INSERT INTO branches(id, story_id, name, created_at) '
      "VALUES('branch-1', 'story-1', '主线', 1)",
    );
    raw.execute(
      "INSERT INTO characters(id, world_id, name) VALUES('character-1', 'world-1', '林合')",
    );
    raw.execute(
      'INSERT INTO memory_records(id, story_id, branch_id, layer, cognition, character_id, content, '
      'importance, pinned, stale, from_seq, to_seq, tags, created_at) '
      "VALUES('memory-1', 'story-1', 'branch-1', 'scene', 'objective', NULL, '旧摘要', 3, 1, 0, 1, 4, '[]', 1)",
    );
    raw.execute(
      'INSERT INTO images(id, story_id, message_id, local_path, prompt, negative_prompt, provider_id, '
      'seed, width, height, created_at) '
      "VALUES('image-1', 'story-1', NULL, '/tmp/a.png', '雨夜', '', 'p1', 42, 832, 480, 5)",
    );
    raw.execute(
      'INSERT INTO images(id, story_id, local_path, created_at) '
      "VALUES('image-unclassified', NULL, '/tmp/b.png', 6)",
    );
  } finally {
    raw.dispose();
  }
  return path;
}

void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('aster_schema_v3_');
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  test('v2 → v3：旧记忆保持故事私有，图片回填世界，新增表可用', () {
    final String path = _createV2Database(temp);
    final AppDatabase db = AppDatabase.open(path);
    addTearDown(db.close);

    expect(db.schemaVersion, kSchemaVersion);
    expect(db.db.userVersion, kSchemaVersion);

    final Map<String, Object?> memory = db.queryOne(
      'SELECT * FROM memory_records WHERE id = ?',
      <Object?>['memory-1'],
    )!;
    expect(memory['content'], '旧摘要');
    expect(memory['story_id'], 'story-1');
    expect(memory['scope'], 'story', reason: '历史摘要不得被自动提升为跨故事共享');
    expect(memory['owner_character_id'], isNull);
    expect(memory['source_story_id'], 'story-1');
    expect(memory['status'], 'active');
    expect(memory['content_hash'], '');

    final Map<String, Object?> image = db.queryOne(
      'SELECT * FROM images WHERE id = ?',
      <Object?>['image-1'],
    )!;
    expect(image['prompt'], '雨夜');
    expect(image['world_id'], 'world-1', reason: '按来源故事回填世界分类');
    expect(image['source_type'], 'generated');
    expect(image['mime'], '');
    final Map<String, Object?> unclassified = db.queryOne(
      'SELECT world_id FROM images WHERE id = ?',
      <Object?>['image-unclassified'],
    )!;
    expect(unclassified['world_id'], isNull, reason: '无来源故事的图片进入未分类，不丢弃');

    final Map<String, Object?> character = db.queryOne(
      'SELECT identity_id FROM characters WHERE id = ?',
      <Object?>['character-1'],
    )!;
    expect(character['identity_id'], isNull);

    // Tables introduced by v3 are writable.
    db.db.execute(
      'INSERT INTO story_memory_prefs(story_id, inherit_shared, updated_at) VALUES(?, 0, 1)',
      <Object?>['story-1'],
    );
    expect(
      db.scalarInt('SELECT inherit_shared FROM story_memory_prefs WHERE story_id = ?',
          <Object?>['story-1']),
      0,
    );
    db.db.execute(
      'INSERT INTO plugins(id, name, version, installed_at, updated_at) VALUES(?, ?, ?, 1, 1)',
      <Object?>['p1', '插件', '1.0.0'],
    );
    db.db.execute(
      'INSERT INTO image_tasks(id, mode, state, created_at, updated_at) VALUES(?, ?, ?, 1, 1)',
      <Object?>['t1', 'text2img', 'failed'],
    );
    db.db.execute(
      'INSERT INTO art_refs(id, asset_id, kind, owner_id, created_at) VALUES(?, ?, ?, ?, 1)',
      <Object?>['r1', 'image-1', 'storyCover', 'story-1'],
    );
    expect(db.scalarInt('SELECT count(*) FROM art_refs'), 1);

    // Idempotent.
    db.migrate();
    db.migrate();
    expect(db.db.userVersion, kSchemaVersion);
    expect(db.scalarInt('SELECT count(*) FROM memory_records'), 1);
    expect(db.scalarInt('SELECT count(*) FROM images'), 2);
  });

  test('迁移后新记忆可以写入共享作用域，删除来源故事把来源置空', () {
    final String path = _createV2Database(temp);
    final AppDatabase db = AppDatabase.open(path);
    addTearDown(db.close);

    db.db.execute(
      'INSERT INTO memory_records(id, story_id, branch_id, layer, content, created_at, scope, '
      'owner_character_id, source_story_id, source_branch_id, status, content_hash, updated_at) '
      "VALUES('shared-1', NULL, NULL, 'canon', '共享事实', 10, 'character', 'identity.x', "
      "'story-1', 'branch-1', 'active', 'hash-1', 10)",
    );
    db.db.execute('DELETE FROM stories WHERE id = ?', <Object?>['story-1']);
    final Map<String, Object?>? shared =
        db.queryOne('SELECT * FROM memory_records WHERE id = ?', <Object?>['shared-1']);
    expect(shared, isNotNull, reason: '删除故事不能级联删除共享记忆');
    expect(shared!['source_story_id'], isNull, reason: '外键必须 SET NULL，不能留下悬空 id');
  });
}
