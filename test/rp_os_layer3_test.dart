// RP-OS 第三层：群聊调度增强、确定性/可选 Critic、叙事推进闭环。
import 'dart:convert';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/outline.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/turn.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/group_chat.dart';
import 'package:aster_rp/core/services/narrative_critic.dart';
import 'package:aster_rp/core/services/outline_service.dart';
import 'package:aster_rp/core/services/scene_manager.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';

class _Ids {
  int _n = 0;
  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

final DateTime _t0 = DateTime.utc(2026, 12, 3, 9);

class _Adapter implements TextAdapter {
  _Adapter({this.streamText = '雨声敲打着窗。', this.failOnStreamCall = 0});
  String streamText;
  String completeText = '';
  int failOnStreamCall;
  int streamCalls = 0;
  int completeCalls = 0;

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    streamCalls += 1;
    if (failOnStreamCall > 0 && streamCalls == failOnStreamCall) {
      throw AppException(FailureKind.server, 'simulated provider failure');
    }
    yield GenerationChunk(delta: streamText);
    yield const GenerationChunk(done: true, finishReason: 'stop');
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    completeCalls += 1;
    return GenerationResult(
      text: completeText,
      finishReason: 'stop',
      model: request.model,
      usage: const TokenUsage(promptTokens: 50, completionTokens: 20),
    );
  }

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {}
}

class _H {
  _H(this.db, this.rt, this.adapter, this.worldId, this.storyId, this.branchId, this.providerId);
  final AppDatabase db;
  final AppRuntime rt;
  final _Adapter adapter;
  final String worldId;
  final String storyId;
  final String branchId;
  final String providerId;

  StorySession session() => StorySession(rt, story: rt.stories.byId(storyId)!)..load();
}

_H _build(AppDatabase db, {_Adapter? adapter, StorySettings settings = const StorySettings()}) {
  final _Adapter a = adapter ?? _Adapter();
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    clock: FixedClock(_t0),
    secrets: MemorySecretStore(),
    newId: _Ids().call,
    textAdapterOverride: (ProviderProfile _) => a,
  );
  final String worldId = rt.newId();
  rt.worlds.upsert(World(
    id: worldId,
    title: '雾港',
    premise: '雨夜码头',
    setting: '1927 年',
    rules: '没有超自然力量',
    tone: '冷硬',
    createdAt: _t0,
    updatedAt: _t0,
  ));
  final String personaId = rt.newId();
  rt.worlds.upsertPersona(Persona(id: personaId, worldId: worldId, name: '沈默'));
  rt.worlds.upsertCharacter(Character(
    id: 'c-core',
    worldId: worldId,
    name: '林合',
    role: '警探',
    importance: 5,
    sortOrder: 1,
    aliases: const <String>['老林'],
  ));
  rt.worlds.upsertCharacter(Character(
    id: 'c-new',
    worldId: worldId,
    name: '周沉',
    role: '船工',
    importance: 2,
    sortOrder: 2,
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
      createdAt: _t0,
      updatedAt: _t0,
      settings: settings.copyWith(groupMaxSpeakers: 2),
    ),
    Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: _t0),
  );
  rt.states.insertSnapshot(
    id: rt.newId(),
    storyId: storyId,
    branchId: branchId,
    version: 0,
    seq: 0,
    state: StoryState(<String, Object?>{'scene': <String, Object?>{'location': '码头仓库'}}),
    createdAt: _t0,
  );
  final String providerId = rt.newId();
  rt.providers.upsert(
    ProviderProfile(
      id: providerId,
      name: 'fake',
      kind: ProviderKind.openAiCompatible,
      baseUrl: 'https://example.invalid/v1',
      defaultModel: 'fake-1',
      contextWindow: 16000,
      enabled: true,
      createdAt: _t0,
      updatedAt: _t0,
    ),
    at: _t0,
  );
  rt.stories.updateSettings(
    storyId,
    rt.stories.byId(storyId)!.settings.copyWith(
      providerId: providerId,
      modelId: 'fake-1',
      summarizeEveryTurns: 0,
    ),
  );
  rt.auth.setGrant(
    storyId: storyId,
    providerId: providerId,
    category: DataCategory.chat,
    allowed: true,
    at: _t0,
  );
  return _H(db, rt, a, worldId, storyId, branchId, providerId);
}

void main() {
  group('GroupChatScheduler 增强', () {
    test('场景关键词命中加权；新角色（importance 2）不抢核心角色戏份', () {
      final GroupChatScheduler scheduler = GroupChatScheduler();
      const Character core = Character(
        id: 'core',
        worldId: 'w',
        name: '林合',
        role: '警探',
        importance: 5,
        sortOrder: 1,
      );
      const Character boatman = Character(
        id: 'new',
        worldId: 'w',
        name: '周沉',
        role: '船工',
        importance: 2,
        sortOrder: 2,
      );
      final SpeakerPlan plan = scheduler.plan(
        cast: <Character>[core, boatman],
        recent: const <Message>[],
        playerInput: '接下来怎么办？',
        sceneKeywords: const <String>['船工'],
      );
      expect(plan.scores['new']!, greaterThan(0));
      expect(plan.speakers.first.id, 'core',
          reason: '场景关键词加权不能让新配角压过核心角色');
      expect(plan.scores['core']!, greaterThan(plan.scores['new']!));
      // 仅船工命中关键词且核心不在场时，船工自然排在前面。
      final SpeakerPlan onlyBoatman = scheduler.plan(
        cast: <Character>[core, boatman],
        recent: const <Message>[],
        playerInput: '船工在吗？',
        sceneKeywords: const <String>['船工'],
        excludedCharacterIds: const <String>{'core'},
      );
      expect(onlyBoatman.speakers.single.id, 'new');
    });

    test('GroupChatRunner：玩家消息只存一次；某一角色回合失败不无限重试/不串台', () async {
      final _H h = _build(AppDatabase.inMemory(), adapter: _Adapter(streamText: '角色回应。'));
      addTearDown(h.db.close);
      final StorySession session = h.session();
      final GroupChatRunner runner = GroupChatRunner(session);
      final List<GroupChatEvent> events = await runner.run('我推开门。').toList();
      expect(events.whereType<GroupPlanEvent>().single.scenePlan, isNotNull);
      expect(events.last, isA<GroupFinishedEvent>());
      final List<Message> users = session
          .recent(limit: 20)
          .where((Message m) => m.role == MessageRole.user)
          .toList();
      expect(users.length, 1, reason: '群聊一拍只保存一条玩家消息');
      final List<Message> replies = session
          .recent(limit: 20)
          .where((Message m) => m.role == MessageRole.character)
          .toList();
      expect(replies.length, 2);
      expect(replies.map((Message m) => m.characterId).toSet().length, 2);

      // 第二个角色回合失败：停止后续发言，只保留一次玩家消息。
      final _H fail = _build(
        AppDatabase.inMemory(),
        adapter: _Adapter(streamText: '角色回应。', failOnStreamCall: 2),
      );
      addTearDown(fail.db.close);
      final StorySession failSession = fail.session();
      final GroupChatRunner failRunner = GroupChatRunner(failSession);
      final List<GroupChatEvent> failEvents = await failRunner.run('我推开门。').toList();
      final GroupFinishedEvent finished = failEvents.whereType<GroupFinishedEvent>().last;
      expect(finished.stoppedByFailure, isTrue);
      expect(fail.adapter.streamCalls, 2, reason: '失败后不再无限重试其他角色');
      final int userCount = failSession
          .recent(limit: 20)
          .where((Message m) => m.role == MessageRole.user)
          .length;
      expect(userCount, 1);
    });
  });

  group('NarrativeCritic', () {
    test('确定性检查零模型调用：未知角色路径/别名冲突/知识泄漏/未知发言者', () {
      final _H h = _build(AppDatabase.inMemory());
      addTearDown(h.db.close);
      // 别名冲突
      h.rt.worlds.upsertCharacter(Character(
        id: 'c-dup',
        worldId: h.worldId,
        name: '阿海',
        aliases: const <String>['老林'],
      ));
      // 未知角色状态路径
      final StorySession session = h.session();
      session.setUserStateValue('characters.ghost.mood', '警惕');
      h.rt.knowledge.upsert(KnowledgeEntry(
        id: h.rt.newId(),
        storyId: h.storyId,
        characterId: 'c-new',
        subject: '仓库',
        statement: '仓库地下有一条密道',
        certainty: 1,
        secret: true,
        createdAt: _t0,
      ));
      final Character core = session.cast.firstWhere((Character c) => c.id == 'c-core');
      final List<CriticIssue> issues = h.rt.critic.deterministicIssues(
        session: session,
        prose: '林合说：仓库地下有一条密道。',
        speaker: core,
      );
      final List<String> codes = issues.map((CriticIssue i) => i.code).toList();
      expect(codes, contains('unknown_character_path'));
      expect(codes, contains('alias_conflict'));
      expect(codes, contains('knowledge_leak'));
      expect(h.adapter.completeCalls, 0);
    });

    test('提交后确定性 Critic 零调用并写入 trace；可按需只跑可选 LLM 审稿', () async {
      final _H h = _build(AppDatabase.inMemory(), adapter: _Adapter(streamText: '雨夜的码头很安静。'));
      addTearDown(h.db.close);
      final StorySession session = h.session();
      session.setUserStateValue('characters.ghost.mood', '警惕');
      final List<TurnEvent> events = await session.send('我推开门。').toList();
      expect(events.last, isA<TurnCommitted>());
      final Turn stored = h.rt.turns.recent(h.branchId, limit: 1).single;
      final Map<String, Object?> trace =
          (jsonDecode(stored.traceJson) as Map).cast<String, Object?>();
      final Map<String, Object?> critic =
          (trace['critic']! as Map).cast<String, Object?>();
      final List<Object?> issues = critic['issues']! as List<Object?>;
      expect(
        issues.any((Object? e) =>
            e is Map && e['code'] == 'unknown_character_path'),
        isTrue,
        reason: '提交后确定性 Critic 应把问题写入 trace',
      );
      expect(h.adapter.completeCalls, 0, reason: '默认 Critic 零模型调用');
      final List<CriticIssue> onlyLlm = await h.rt.critic.review(
        session: session,
        prose: '正文。',
        includeDeterministic: false,
      );
      expect(onlyLlm, isEmpty);
    });

    test('默认关闭 Critic 不调用模型；开启后结构化问题、不阻塞提交、有审计、无授权跳过', () async {
      final AppDatabase db = AppDatabase.inMemory();
      final _H h = _build(db, adapter: _Adapter());
      addTearDown(db.close);
      final String utilityId = h.rt.newId();
      h.rt.providers.upsert(
        ProviderProfile(
          id: utilityId,
          name: 'utility',
          kind: ProviderKind.openAiCompatible,
          baseUrl: 'https://example.invalid/v1',
          defaultModel: 'util-1',
          contextWindow: 16000,
          enabled: true,
          createdAt: _t0,
          updatedAt: _t0,
        ),
        at: _t0,
      );
      final Story story = h.rt.stories.byId(h.storyId)!;
      h.rt.stories.updateSettings(
        h.storyId,
        story.settings.copyWith(
          useUtilityModel: true,
          utilityProviderId: utilityId,
          utilityModelId: 'util-model',
          enableCritic: true,
        ),
      );
      h.rt.auth.setGrant(
        storyId: h.storyId,
        providerId: utilityId,
        category: DataCategory.chat,
        allowed: true,
        at: _t0,
      );
      h.adapter.completeText = '```json\n{"issues":[{"severity":"warning","code":"ooc",'
          '"characterId":"c-core","evidence":"林合笑了","message":"林合不会这样笑","suggestion":"改成沉默"}]}\n```';
      final StorySession session = h.session();
      final Character core = session.cast.firstWhere((Character c) => c.id == 'c-core');
      final List<CriticIssue> issues = await h.rt.critic.review(
        session: session,
        prose: '林合笑了。',
        speaker: core,
      );
      expect(h.adapter.completeCalls, 1);
      expect(issues.any((CriticIssue i) => i.code == 'ooc' && i.source == 'llm'), isTrue);
      final List<Map<String, Object?>> audits = db.query(
        'SELECT * FROM outbound_audit WHERE story_id = ? AND model = ?',
        <Object?>[h.storyId, 'util-model'],
      );
      expect(audits.length, 1);

      // 撤销授权：静默跳过模型调用
      h.rt.auth.setGrant(
        storyId: h.storyId,
        providerId: utilityId,
        category: DataCategory.chat,
        allowed: false,
        at: _t0,
      );
      final List<CriticIssue> skipped = await h.rt.critic.review(
        session: session,
        prose: '林合笑了。',
        speaker: core,
      );
      expect(h.adapter.completeCalls, 1, reason: '无授权时不得外发');
      expect(skipped.any((CriticIssue i) => i.source == 'llm'), isFalse);

      // 关闭开关：零模型调用
      h.rt.stories.updateSettings(
        h.storyId,
        h.rt.stories.byId(h.storyId)!.settings.copyWith(enableCritic: false),
      );
      await h.rt.critic.review(session: session, prose: '林若笑了。', speaker: core);
      expect(h.adapter.completeCalls, 1);
    });
  });

  group('可选 LLM 场景导演（默认关闭）', () {
    test('默认零调用；开启后结构化计划、ID 过滤与上限 clamp、有审计、坏 JSON 回退', () async {
      final AppDatabase db = AppDatabase.inMemory();
      final _H h = _build(db, adapter: _Adapter());
      addTearDown(db.close);
      final StorySession session = h.session();

      // 默认关闭：零模型调用
      final ScenePlan offPlan = await session.planScene(
        playerInput: '你怎么看？',
        speakerIds: const <String>['c-core', 'c-new'],
        speakerCount: 2,
      );
      expect(offPlan.deterministic, isTrue);
      expect(h.adapter.completeCalls, 0);

      final String utilityId = h.rt.newId();
      h.rt.providers.upsert(
        ProviderProfile(
          id: utilityId,
          name: 'director-utility',
          kind: ProviderKind.openAiCompatible,
          baseUrl: 'https://example.invalid/v1',
          defaultModel: 'util-1',
          contextWindow: 16000,
          enabled: true,
          createdAt: _t0,
          updatedAt: _t0,
        ),
        at: _t0,
      );
      Story story = h.rt.stories.byId(h.storyId)!;
      h.rt.stories.updateSettings(
        h.storyId,
        story.settings.copyWith(
          useUtilityModel: true,
          utilityProviderId: utilityId,
          utilityModelId: 'util-model',
          enableDirector: true,
          groupMaxSpeakers: 2,
        ),
      );
      h.rt.auth.setGrant(
        storyId: h.storyId,
        providerId: utilityId,
        category: DataCategory.chat,
        allowed: true,
        at: _t0,
      );
      session.load();
      h.adapter.completeText = '{"goal":"让林合试探玩家","beat":"对峙","allowedSpeakerIds":["c-core","ghost"],'
          '"maxSpeakers":9,"advanceOutline":true,"sceneSwitchSuggested":false,"notes":["保持紧张"]}';
      final ScenePlan plan = await session.planScene(
        playerInput: '你怎么看？',
        speakerIds: const <String>['c-core', 'c-new'],
        speakerCount: 2,
      );
      expect(plan.deterministic, isFalse);
      expect(plan.goal, '让林合试探玩家');
      expect(plan.beat, '对峙');
      expect(plan.allowedSpeakerIds, <String>['c-core'], reason: '未知角色 ID 被过滤');
      expect(plan.maxSpeakers, 2, reason: 'clamp 到 groupMaxSpeakers');
      expect(plan.notes, <String>['保持紧张']);
      expect(h.adapter.completeCalls, 1);
      final List<Map<String, Object?>> audits = db.query(
        'SELECT * FROM outbound_audit WHERE story_id = ? AND model = ?',
        <Object?>[h.storyId, 'util-model'],
      );
      expect(audits.length, 1);

      // 坏 JSON 回退确定性，不阻塞
      h.adapter.completeText = 'not-json';
      final ScenePlan fallback = await session.planScene(playerInput: '继续。');
      expect(fallback.deterministic, isTrue);
      expect(fallback.goal, isNotEmpty);
      expect(h.adapter.completeCalls, 2);

      // 无授权：静默跳过
      h.rt.auth.setGrant(
        storyId: h.storyId,
        providerId: utilityId,
        category: DataCategory.chat,
        allowed: false,
        at: _t0,
      );
      final ScenePlan denied = await session.planScene(playerInput: '继续。');
      expect(denied.deterministic, isTrue);
      expect(h.adapter.completeCalls, 2, reason: '未授权不得外发');

      // 再次关闭开关：零调用
      story = h.rt.stories.byId(h.storyId)!;
      h.rt.stories.updateSettings(
        h.storyId,
        story.settings.copyWith(enableDirector: false),
      );
      session.load();
      final ScenePlan disabled = await session.planScene(playerInput: '继续。');
      expect(disabled.deterministic, isTrue);
      expect(h.adapter.completeCalls, 2);
    });
  });

  group('叙事推进闭环', () {
    test('世界大纲 → 故事大纲 → 模型汇报完成 → 撤销回滚', () async {
      final _H h = _build(
        AppDatabase.inMemory(),
        adapter: _Adapter(
          streamText: '雨夜里，线索终于指向码头工会。\n```outline\n{"done":[1]}\n```',
        ),
      );
      addTearDown(h.db.close);
      h.rt.outlineService.replaceNodesFromPlan(h.storyId, const <OutlinePlanNode>[
        OutlinePlanNode(title: '雨夜命案', detail: '码头出现尸体', worldRef: '第一阶段'),
      ]);
      final StorySession session = h.session();
      final List<TurnEvent> events = await session.send('我检查尸体。').toList();
      expect(events.last, isA<TurnCommitted>());
      final OutlineNode after = h.rt.outlineService.nodes(h.storyId).single;
      expect(after.status, OutlineNodeStatus.done);
      expect(after.completedSeq, isNotNull);
      expect(after.worldRef, '第一阶段');

      session.undoLastMessage();
      final OutlineNode rolled = h.rt.outlineService.nodes(h.storyId).single;
      expect(rolled.status, OutlineNodeStatus.pending);
      expect(rolled.completedSeq, isNull);
    });
  });
}
