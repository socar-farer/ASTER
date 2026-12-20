// 保护的不变式：撤销必须是一次真实回滚而不是软标记——消息、state 快照、patch 记录、
// turn 行与 branch head_version 必须一起回到上一轮结束时的位置；否则下一轮生成会同时
// 相信两个版本（正文说已撤销、状态却还在新版本），整条故事线会错位。

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/common.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/turn.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';

/// 固定脚本：每轮一段正文 + 一个 fenced state 块（weather 改写 + rainLevel 递增）。
class FakeAdapter implements TextAdapter {
  FakeAdapter(this.parts);

  final List<String> parts;

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    for (final String part in parts) {
      yield GenerationChunk(delta: part);
      await Future<void>.delayed(Duration.zero);
    }
    yield const GenerationChunk(
      done: true,
      finishReason: 'stop',
      usage: TokenUsage(promptTokens: 900, completionTokens: 120),
    );
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    final StringBuffer b = StringBuffer();
    for (final String p in parts) {
      b.write(p);
    }
    return GenerationResult(
      text: b.toString(),
      usage: const TokenUsage(promptTokens: 900, completionTokens: 120),
      finishReason: 'stop',
      model: request.model,
      latencyMs: 1,
    );
  }

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {}
}

/// 确定性 id，避免同一测试内出现随机差异。
class _SeqIds {
  int _n = 0;
  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

class _Fixed implements Clock {
  _Fixed(this._now);
  final DateTime _now;
  @override
  DateTime nowUtc() => _now;
  @override
  int nowMs() => _now.millisecondsSinceEpoch;
}

void main() {
  test('两轮之后 undo 一次：消息回到 2 条、状态与 head_version 回退到第 1 轮，第二轮 turn 消失', () async {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final DateTime t0 = DateTime.utc(2026, 11, 23, 12);
    final List<String> script = <String>[
      '雨更大了。她把台灯拧暗了一格，',
      '光落在桌面那道划痕上。',
      '\n```state\n'
          '{"ops":['
          '{"kind":"set","path":"scene.weather","value":"大雨"},'
          '{"kind":"increment","path":"flags.rainLevel","value":1}'
          ']}\n```',
    ];

    final AppRuntime rt = AppRuntime.fromDatabase(
      db,
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      clock: _Fixed(t0),
      textAdapterOverride: (ProviderProfile _) => FakeAdapter(script),
    );
    addTearDown(rt.close);

    // ---- fixtures：世界 / 角色 / 故事 / 主线 / 初始快照 / 提供商授权 ----
    final String worldId = rt.newId();
    rt.worlds.upsert(World(
      id: worldId,
      title: '雾港',
      premise: '雨夜的码头',
      setting: '1927 年，南方港城',
      rules: '没有超自然力量',
      tone: '冷静、克制、潮湿',
      createdAt: t0,
      updatedAt: t0,
    ));
    final String personaId = rt.newId();
    rt.worlds.upsertPersona(Persona(
      id: personaId,
      worldId: worldId,
      name: '沈默',
      description: '记者',
    ));
    rt.worlds.upsertCharacter(Character(
      id: rt.newId(),
      worldId: worldId,
      name: '林合',
      role: '警探',
      persona: '沉默寡言，习惯观察别人的手',
      sortOrder: 1,
      status: EntityStatus.active,
    ));

    final String storyId = rt.newId();
    final String branchId = rt.newId();
    rt.stories.create(
      Story(
        id: storyId,
        worldId: worldId,
        title: '第三个雨夜',
        personaId: personaId,
        activeBranchId: branchId,
        createdAt: t0,
        updatedAt: t0,
        lastPlayedAt: t0,
        settings: const StorySettings(maxContextTokens: 4000),
      ),
      Branch(
        id: branchId,
        storyId: storyId,
        name: '主线',
        headVersion: 0,
        isMain: true,
        createdAt: t0,
      ),
    );
    rt.states.insertSnapshot(
      id: rt.newId(),
      storyId: storyId,
      branchId: branchId,
      version: 0,
      seq: 0,
      state: StoryState(<String, Object?>{
        'scene': <String, Object?>{'weather': '小雨', 'location': '码头'},
        'flags': <String, Object?>{'rainLevel': 1},
      }),
      createdAt: t0,
    );

    final String providerId = rt.newId();
    rt.providers.upsert(
      ProviderProfile(
        id: providerId,
        name: 'fake',
        kind: ProviderKind.openAiCompatible,
        baseUrl: 'https://example.invalid/v1',
        defaultModel: 'fake-1',
        contextWindow: 8000,
        enabled: true,
        createdAt: t0,
        updatedAt: t0,
      ),
      at: t0,
    );
    for (final DataCategory c in <DataCategory>[DataCategory.chat, DataCategory.memory]) {
      rt.auth.setGrant(
        storyId: storyId,
        providerId: providerId,
        category: c,
        allowed: true,
        at: t0,
      );
    }

    final StorySession session = StorySession(rt, story: rt.stories.byId(storyId)!);
    session.load();

    // ---- 两轮：每轮 2 条消息、revision +1 ----
    await session.send('我推门进去，雨水顺着袖口往下滴。').toList();
    await session.send('我把伞靠在门边。').toList();

    expect(session.recent(limit: 10).length, 4, reason: '两轮应产生 4 条消息（每轮 输入 + 回复）');
    expect(session.state.revision, 2, reason: '两轮后状态 revision 应为 2');
    expect(session.headVersion, 2, reason: '两轮后 branch head_version 应为 2');
    expect(rt.turns.recent(branchId, limit: 10).length, 2, reason: '两轮应各留一条 turn 审计记录');

    // ---- 撤销一次 ----
    session.undoLastMessage();

    expect(session.recent(limit: 10).length, 2, reason: '撤销整轮：回复与被它触发的玩家输入都应删掉');
    expect(session.recent(limit: 10).last.seq, 2, reason: '撤销后最后一条消息应是第 1 轮的回复 seq=2');
    expect(session.state.revision, 1, reason: '撤销后内存状态必须回退到 revision 1');
    final StoryState? latest = rt.states.latest(branchId);
    expect(latest, isNotNull, reason: '撤销后必须仍能读到一份状态快照');
    expect(latest!.revision, 1, reason: '落库的最新快照必须回退到 revision 1');
    expect(session.headVersion, 1, reason: 'head_version 必须回退到目标快照的 revision');
    expect(rt.turns.recent(branchId, limit: 10).length, 1,
        reason: '第二轮 turn 行必须删除，否则审计里会留下一条不存在的回合');
    expect(rt.turns.recent(branchId, limit: 10).single.status, TurnStatus.committed,
        reason: '保留下来的应是第 1 轮的已提交记录');
    expect(rt.states.patchesForBranch(branchId).length, 1,
        reason: '第二轮 patch 记录必须一并删除，否则状态历史会多出一段无主的变更');
  });
}
