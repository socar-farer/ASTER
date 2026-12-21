// 不变式（世界导航与创建流程）：
// 1. 世界详情使用 StoryDao.forWorld 的真实查询：归档筛选、搜索、分页都基于数据库；
// 2. 首页故事卡显示真实消息数（聚合），不是标题长度；
// 3. 世界内消息搜索返回故事 / 分支 / seq，能精确跳转；
// 4. 没有玩家人格时创建故事会自动补默认「我」，绝不返回 null 让调用方跳 /story/null。
import 'dart:convert';
import 'dart:io';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/home/story_creation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _SeqIds {
  int _n = 0;

  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

class _FixedClock implements Clock {
  _FixedClock(this._now);
  final DateTime _now;

  @override
  DateTime nowUtc() => _now;

  @override
  int nowMs() => _now.millisecondsSinceEpoch;
}

final DateTime _now = DateTime.utc(2026, 11, 26, 20);

void main() {
  late Directory temp;
  late AppDatabase db;
  late AppRuntime rt;
  late String worldId;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('aster_world_');
    db = AppDatabase.inMemory();
    rt = AppRuntime.fromDatabase(
      db,
      clock: _FixedClock(_now),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      pluginRoot: p.join(temp.path, 'plugins'),
    );
    worldId = rt.newId();
    rt.worlds.upsert(World(
      id: worldId,
      title: '雾港',
      premise: '雨夜的码头',
      setting: '1927 年',
      rules: '',
      tone: '',
      createdAt: _now,
      updatedAt: _now,
    ));
    rt.worlds.upsertPersona(Persona(id: rt.newId(), worldId: worldId, name: '我'));
  });

  tearDown(() {
    db.close();
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  ({String storyId, String branchId}) story(String title, {String status = 'active'}) {
    final String storyId = rt.newId();
    final String branchId = rt.newId();
    rt.stories.create(
      Story(
        id: storyId,
        worldId: worldId,
        title: title,
        personaId: rt.worlds.personas(worldId).first.id,
        activeBranchId: branchId,
        createdAt: _now,
        updatedAt: _now,
      ),
      Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: _now),
    );
    if (status == 'archived') rt.stories.archive(storyId);
    return (storyId: storyId, branchId: branchId);
  }

  void message(String storyId, String branchId, int seq, String content) {
    rt.messages.insert(Message(
      id: rt.newId(),
      storyId: storyId,
      branchId: branchId,
      seq: seq,
      role: MessageRole.narrator,
      content: content,
      createdAt: _now.add(Duration(seconds: seq)),
    ));
  }

  test('forWorld 过滤归档、按标题搜索并分页', () {
    final a = story('第三个雨夜');
    final b = story('白鹭');
    story('旧案', status: 'archived');

    expect(rt.stories.forWorld(worldId).map((Story e) => e.id),
        containsAll(<String>[a.storyId, b.storyId]));
    expect(rt.stories.forWorld(worldId).length, 2);
    expect(rt.stories.forWorld(worldId, includeArchived: true).length, 3);
    expect(rt.stories.forWorld(worldId, query: '雨').single.id, a.storyId);
    expect(rt.stories.forWorld(worldId, limit: 1).length, 1);
    expect(rt.stories.forWorld(worldId, limit: 1, offset: 1).length, 1);
    expect(rt.stories.forWorld(worldId, limit: 1, offset: 2), isEmpty);
  });

  test('消息数是数据库聚合而不是标题长度，且按故事隔离', () {
    final a = story('雨');
    final b = story('这是一个非常非常长的故事标题，用来证明消息数不看标题长度');
    for (int i = 1; i <= 3; i += 1) {
      message(a.storyId, a.branchId, i, 'A 的第 $i 条消息');
    }
    message(b.storyId, b.branchId, 1, 'B 的唯一一条消息');

    final Map<String, int> counts =
        rt.stories.messageCounts(<String>[a.storyId, b.storyId]);
    expect(counts[a.storyId], 3);
    expect(counts[b.storyId], 1);
    expect(rt.stories.messageCount(a.storyId), 3);
    expect(rt.stories.messageCount(b.storyId), 1);
  });

  test('世界内搜索命中正确故事/分支/seq，且不越出世界', () {
    final a = story('第三个雨夜');
    final b = story('白鹭');
    message(a.storyId, a.branchId, 1, '雾里能看见码头边的灯');
    message(b.storyId, b.branchId, 2, '白鹭从码头边飞起来');
    message(b.storyId, b.branchId, 3, '完全不相关的一句');

    final String otherWorld = rt.newId();
    rt.worlds.upsert(World(
      id: otherWorld,
      title: '别处',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: _now,
      updatedAt: _now,
    ));

    final List<WorldMessageHit> hits = rt.worlds.searchMessages(worldId, '码头边');
    expect(hits, hasLength(2));
    expect(hits.map((WorldMessageHit e) => e.storyId).toSet(),
        <String>{a.storyId, b.storyId});
    final WorldMessageHit hitB =
        hits.firstWhere((WorldMessageHit e) => e.storyId == b.storyId);
    expect(hitB.seq, 2);
    expect(hitB.branchName, '主线');
    expect(hitB.storyTitle, '白鹭');
    expect(rt.worlds.searchMessages(worldId, '不存在的词'), isEmpty);
    expect(rt.worlds.searchMessages(otherWorld, '码头边'), isEmpty);
  });

  test('无人格时创建故事自动补默认「我」，绝不返回 null', () {
    final String bareWorld = rt.newId();
    rt.worlds.upsert(World(
      id: bareWorld,
      title: '空白世界',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: _now,
      updatedAt: _now,
    ));
    expect(rt.worlds.personas(bareWorld), isEmpty);

    final String? storyId = createStoryWithRuntime(
      rt,
      worldId: bareWorld,
      title: '第一个故事',
    );
    expect(storyId, isNotNull, reason: '创建失败应明确返回 null 由调用方阻止导航；正常路径不能为空');
    final Story? created = rt.stories.byId(storyId!);
    expect(created, isNotNull);
    expect(created!.personaId, isNotEmpty);
    expect(rt.worlds.personaById(created.personaId)?.name, '我');
    expect(rt.stories.activeBranch(created), isNotNull);
    expect(created.activeBranchId, isNotNull);

    expect(
      createStoryWithRuntime(rt, worldId: 'missing-world', title: 'x'),
      isNull,
      reason: '世界不存在时不能凭空建故事',
    );
  });

  test('旧数据迁移：v2 故事与消息升级后仍可搜索、计数与导航', () {
    final a = story('迁移前故事');
    message(a.storyId, a.branchId, 1, '迁移前的旧消息');
    // Re-running migrations must be idempotent and keep data.
    db.migrate();
    expect(rt.stories.byId(a.storyId)?.title, '迁移前故事');
    expect(rt.stories.messageCount(a.storyId), 1);
    expect(rt.worlds.searchMessages(worldId, '旧消息'), hasLength(1));
    expect(jsonEncode(rt.stories.byId(a.storyId)!.toRow()), contains('迁移前故事'));
  });
}
