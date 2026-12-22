// RP-OS 第四层：ModelRouter 任务路由/能力裁剪、提示词缓存 trace、timing、预算降级。
import 'dart:convert';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/context/context_compiler.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/turn.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/model_router.dart';
import 'package:aster_rp/core/services/scene_manager.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';

class _Ids {
  int _n = 0;
  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

class _StepClock implements Clock {
  _StepClock(this._now);
  DateTime _now;
  void advance(Duration d) => _now = _now.add(d);
  @override
  DateTime nowUtc() => _now;
  @override
  int nowMs() => _now.millisecondsSinceEpoch;
}

final DateTime _t0 = DateTime.utc(2026, 12, 4, 9);

class _Adapter implements TextAdapter {
  _Adapter({this.clock});
  String streamText = '雨声敲打着窗。';
  final _StepClock? clock;
  int streamCalls = 0;
  int failStreamCalls = 0;
  final List<GenerationRequest> streamRequests = <GenerationRequest>[];

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    streamCalls += 1;
    streamRequests.add(request);
    if (streamCalls <= failStreamCalls) {
      throw AppException(FailureKind.network, 'primary unavailable');
    }
    clock?.advance(const Duration(milliseconds: 120));
    yield GenerationChunk(delta: streamText);
    clock?.advance(const Duration(milliseconds: 380));
    yield const GenerationChunk(done: true, finishReason: 'stop');
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    return GenerationResult(
      text: streamText,
      finishReason: 'stop',
      model: request.model,
      usage: const TokenUsage(promptTokens: 10, completionTokens: 5),
    );
  }

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {}
}

class _H {
  _H(this.db, this.rt, this.adapter, this.clock, this.worldId, this.storyId, this.branchId,
      this.mainId, this.utilityId, this.fallbackId);
  final AppDatabase db;
  final AppRuntime rt;
  final _Adapter adapter;
  final _StepClock clock;
  final String worldId;
  final String storyId;
  final String branchId;
  final String mainId;
  final String utilityId;
  final String fallbackId;
}

_H _build(AppDatabase db, {TextAdapter Function(ProviderProfile)? adapterFactory}) {
  final _StepClock clock = _StepClock(_t0);
  final _Adapter adapter = _Adapter(clock: clock);
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    clock: clock,
    secrets: MemorySecretStore(),
    newId: _Ids().call,
    textAdapterOverride: adapterFactory ?? (ProviderProfile _) => adapter,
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
      settings: const StorySettings(summarizeEveryTurns: 0),
    ),
    Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: _t0),
  );
  rt.states.insertSnapshot(
    id: rt.newId(),
    storyId: storyId,
    branchId: branchId,
    version: 0,
    seq: 0,
    state: StoryState(<String, Object?>{
      'scene': <String, Object?>{'location': '码头'},
    }),
    createdAt: _t0,
  );
  final String mainId = rt.newId();
  final String utilityId = rt.newId();
  final String fallbackId = rt.newId();
  rt.providers.upsert(
    ProviderProfile(
      id: mainId,
      name: 'main',
      kind: ProviderKind.openAiCompatible,
      baseUrl: 'https://example.invalid/v1',
      defaultModel: 'main-1',
      contextWindow: 8000,
      enabled: true,
      capabilities: const ProviderCapabilities(
        temperature: true,
        topP: true,
        frequencyPenalty: false,
        presencePenalty: false,
        minP: false,
        stopSequences: false,
      ),
      createdAt: _t0,
      updatedAt: _t0,
    ),
    at: _t0,
  );
  rt.providers.upsert(
    ProviderProfile(
      id: utilityId,
      name: 'utility',
      kind: ProviderKind.openAiCompatible,
      baseUrl: 'https://example.invalid/v1',
      defaultModel: 'util-1',
      contextWindow: 8000,
      enabled: true,
      createdAt: _t0,
      updatedAt: _t0,
    ),
    at: _t0,
  );
  rt.providers.upsert(
    ProviderProfile(
      id: fallbackId,
      name: 'fallback',
      kind: ProviderKind.openAiCompatible,
      baseUrl: 'https://example.invalid/v1',
      defaultModel: 'fallback-1',
      contextWindow: 8000,
      enabled: true,
      createdAt: _t0,
      updatedAt: _t0,
    ),
    at: _t0,
  );
  rt.stories.updateSettings(
    storyId,
    rt.stories.byId(storyId)!.settings.copyWith(
      providerId: mainId,
      modelId: 'main-model',
      useUtilityModel: true,
      utilityProviderId: utilityId,
      utilityModelId: 'util-model',
      fallbackProviderId: fallbackId,
      fallbackModelId: 'fallback-model',
    ),
  );
  for (final String pid in <String>[mainId, utilityId, fallbackId]) {
    rt.auth.setGrant(
      storyId: storyId,
      providerId: pid,
      category: DataCategory.chat,
      allowed: true,
      at: _t0,
    );
  }
  return _H(db, rt, adapter, clock, worldId, storyId, branchId, mainId, utilityId, fallbackId);
}

void main() {
  test('ModelRouter 任务路由：prose=主模型、提取/摘要/大纲/图片=副模型、critic 无副模型时禁用', () {
    final _H h = _build(AppDatabase.inMemory());
    addTearDown(h.db.close);
    final StorySettings settings = h.rt.stories.byId(h.storyId)!.settings;
    final ModelRouter router = h.rt.modelRouter;

    final ModelRoute prose = router.route(settings, ModelTask.prose)!;
    expect(prose.provider.id, h.mainId);
    expect(prose.model, 'main-model');
    expect(prose.isUtility, isFalse);

    for (final ModelTask task in <ModelTask>[
      ModelTask.utilityExtract,
      ModelTask.summary,
      ModelTask.outline,
      ModelTask.imagePrompt,
      ModelTask.critic,
    ]) {
      final ModelRoute route = router.route(settings, task)!;
      expect(route.provider.id, h.utilityId, reason: '$task 应走副模型');
      expect(route.model, 'util-model');
      expect(route.isUtility, isTrue);
    }

    // 关闭副模型：提取/摘要/大纲回落到主模型，critic 禁用。
    final StorySettings noUtility = settings.copyWith(useUtilityModel: false);
    expect(router.route(noUtility, ModelTask.summary)!.provider.id, h.mainId);
    expect(router.route(noUtility, ModelTask.utilityExtract)!.provider.id, h.mainId);
    expect(router.route(noUtility, ModelTask.critic), isNull);
  });

  test('备用路由仅在显式配置且可用时提供，candidates 按主→备顺序', () {
    final _H h = _build(AppDatabase.inMemory());
    addTearDown(h.db.close);
    final StorySettings settings = h.rt.stories.byId(h.storyId)!.settings;
    final ModelRouter router = h.rt.modelRouter;
    final List<ModelRoute> routes = router.candidates(settings, ModelTask.summary);
    expect(routes.length, 2);
    expect(routes.first.provider.id, h.utilityId);
    expect(routes.first.isFallback, isFalse);
    expect(routes.last.provider.id, h.fallbackId);
    expect(routes.last.model, 'fallback-model');
    expect(routes.last.isFallback, isTrue);

    final StorySettings noFallback =
        settings.copyWith(clearFallbackProvider: true, clearFallbackModel: true);
    expect(router.candidates(noFallback, ModelTask.summary).length, 1);
    expect(router.route(noFallback, ModelTask.summary)!.hasFallback, isFalse);
  });

  test('buildRequest 只发送端点支持的参数，不伪造不支持字段', () {
    final _H h = _build(AppDatabase.inMemory());
    addTearDown(h.db.close);
    final StorySettings settings = h.rt.stories.byId(h.storyId)!.settings;
    final ModelRouter router = h.rt.modelRouter;
    final ModelRoute route = router.route(settings, ModelTask.prose)!;
    final GenerationRequest req = router.buildRequest(
      route: route,
      messages: const <ChatMessage>[ChatMessage('user', 'hi')],
      maxTokens: 300,
      stream: true,
      temperature: 1.8,
      topP: 0.9,
      stop: const <String>['\n\n'],
      frequencyPenalty: 0.5,
      presencePenalty: 0.4,
      minP: 0.1,
    );
    expect(req.model, 'main-model');
    expect(req.maxTokens, 300);
    expect(req.stop, isEmpty, reason: 'stopSequences 不支持时不发送');
    expect(req.frequencyPenalty, isNull);
    expect(req.presencePenalty, isNull);
    expect(req.minP, isNull);
    expect(req.reasoningEffort, isNull);
    final Map<String, Object?> body = req.toBody(route.provider.capabilities);
    expect(body.containsKey('frequency_penalty'), isFalse);
    expect(body.containsKey('presence_penalty'), isFalse);
    expect(body.containsKey('min_p'), isFalse);
    expect(body.containsKey('stop'), isFalse);
    expect(body['temperature'], 1.8);
  });

  test('显式备用接口：主接口无输出失败时切换、写 trace 与审计；未授权/主成功不切换', () async {
    final _Adapter primary = _Adapter()..streamText = 'primary';
    final _Adapter fallback = _Adapter()..streamText = 'fallback';
    final _H h = _build(
      AppDatabase.inMemory(),
      adapterFactory: (ProviderProfile p) => p.name == 'main' ? primary : fallback,
    );
    addTearDown(h.db.close);
    primary.failStreamCalls = 1;
    final StorySession session = StorySession(h.rt, story: h.rt.stories.byId(h.storyId)!)..load();
    final List<TurnEvent> events = await session.send('我推开门。').toList();
    expect(events.last, isA<TurnCommitted>());
    final TurnCommitted committed = events.whereType<TurnCommitted>().single;
    expect(committed.reply.content, contains('fallback'));
    expect(primary.streamCalls, 1);
    expect(fallback.streamCalls, 1);
    final List<Map<String, Object?>> audits = h.db.query(
      'SELECT * FROM outbound_audit WHERE story_id = ? ORDER BY created_at ASC',
      <Object?>[h.storyId],
    );
    expect(audits.any((Map<String, Object?> a) => a['model'] == 'fallback-model'), isTrue,
        reason: '备用接口调用必须留审计');
    final Turn stored = h.rt.turns.recent(h.branchId, limit: 1).single;
    final Map<String, Object?> trace =
        (jsonDecode(stored.traceJson) as Map).cast<String, Object?>();
    final Map<String, Object?> fbInfo =
        (trace['fallback']! as Map).cast<String, Object?>();
    expect(fbInfo['providerId'], h.fallbackId);
    expect(fbInfo['model'], 'fallback-model');
    expect(fbInfo['reason'], FailureKind.network.name);

    // 备用未授权：不得静默切换，按主错误失败。
    h.rt.auth.setGrant(
      storyId: h.storyId,
      providerId: h.fallbackId,
      category: DataCategory.chat,
      allowed: false,
      at: _t0,
    );
    primary.failStreamCalls = 2;
    fallback.streamCalls = 0;
    final int fbAuditsBefore = h.db.scalarInt(
      "SELECT count(*) FROM outbound_audit WHERE model = 'fallback-model'",
    );
    final List<TurnEvent> deniedEvents = await session.send('再来一次。').toList();
    expect(deniedEvents.last, isA<TurnFailed>());
    expect(fallback.streamCalls, 0, reason: '无授权时不能调用备用接口');
    final int fbAuditsAfter = h.db.scalarInt(
      "SELECT count(*) FROM outbound_audit WHERE model = 'fallback-model'",
    );
    expect(fbAuditsAfter, fbAuditsBefore, reason: '不得为未授权备用接口写外发审计');

    // 主接口成功：不触碰备用接口。
    h.rt.auth.setGrant(
      storyId: h.storyId,
      providerId: h.fallbackId,
      category: DataCategory.chat,
      allowed: true,
      at: _t0,
    );
    primary.failStreamCalls = 2; // 第 3 次调用成功
    fallback.streamCalls = 0;
    final List<TurnEvent> okEvents = await session.send('第三次。').toList();
    expect(okEvents.last, isA<TurnCommitted>());
    expect(fallback.streamCalls, 0);
  });

  test('timing：ttft_ms / total_ms 真实写入 Turn（注入时钟确定性）', () async {
    final _H h = _build(AppDatabase.inMemory());
    addTearDown(h.db.close);
    final StorySession session = StorySession(h.rt, story: h.rt.stories.byId(h.storyId)!)..load();
    final List<TurnEvent> events = await session.send('我推开门。').toList();
    final TurnCommitted committed = events.whereType<TurnCommitted>().single;
    expect(committed.turn.ttftMs, 120);
    expect(committed.turn.totalMs, 500);
    final Turn stored = h.rt.turns.recent(h.branchId, limit: 1).single;
    expect(stored.ttftMs, 120);
    expect(stored.totalMs, 500);
    expect(stored.traceJson, isNotEmpty);
    expect(events.whereType<TurnStageEvent>().map((TurnStageEvent e) => e.stage),
        containsAll(<TurnStage>[TurnStage.generating, TurnStage.validating, TurnStage.committing]));
  });

  test('trace 记录 prefixHash / cacheableTokens / volatileTokens，且可 JSON 往返', () {
    final _H h = _build(AppDatabase.inMemory());
    addTearDown(h.db.close);
    final Story story = h.rt.stories.byId(h.storyId)!;
    final World world = h.rt.worlds.byId(h.worldId)!;
    CompiledPrompt compile(StoryState state, {StorySettings? settings}) =>
        const ContextCompiler().compile(CompileRequest(
          story: story.copyWith(settings: settings ?? story.settings),
          world: world,
          characters: h.rt.worlds.characters(h.worldId),
          persona: h.rt.worlds.personas(h.worldId).first,
          state: state,
          transcript: const <Message>[],
          playerInput: '我推开门。',
        ));
    final StoryState s1 = StoryState(<String, Object?>{'scene': <String, Object?>{'location': '码头'}});
    final CompiledPrompt a = compile(s1);
    final CompiledPrompt b = compile(s1);
    expect(a.trace.prefixHash, isNotEmpty);
    expect(a.trace.prefixHash, b.trace.prefixHash, reason: '相同静态前缀哈希稳定');
    expect(a.trace.cacheableTokens, greaterThan(0));
    expect(a.trace.volatileTokens, greaterThanOrEqualTo(0));
    final GenerationTrace back = GenerationTrace.fromJson(
      a.trace.toJson().map((Object? k, Object? v) => MapEntry(k.toString(), v)),
    );
    expect(back.prefixHash, a.trace.prefixHash);
    expect(back.cacheableTokens, a.trace.cacheableTokens);
    expect(back.volatileTokens, a.trace.volatileTokens);

    final CompiledPrompt changed = compile(
      StoryState(<String, Object?>{'scene': <String, Object?>{'location': '码头'}}),
      settings: story.settings.copyWith(temperature: 0.3),
    );
    expect(changed.trace.prefixHash, a.trace.prefixHash,
        reason: '采样参数不影响静态前缀内容');
    final CompiledPrompt stateChanged = compile(
      StoryState(<String, Object?>{'scene': <String, Object?>{'location': '仓库'}}),
    );
    expect(stateChanged.trace.prefixHash, isNot(a.trace.prefixHash),
        reason: '状态变化会改变前缀哈希');
  });

  test('cacheFriendly 布局：状态移出静态前缀，状态修订变化时 prefixHash 保持稳定', () {
    final _H h = _build(AppDatabase.inMemory());
    addTearDown(h.db.close);
    final Story story = h.rt.stories.byId(h.storyId)!;
    final World world = h.rt.worlds.byId(h.worldId)!;
    CompiledPrompt compile(StoryState state, StorySettings settings) =>
        const ContextCompiler().compile(CompileRequest(
          story: story.copyWith(settings: settings),
          world: world,
          characters: h.rt.worlds.characters(h.worldId),
          persona: h.rt.worlds.personas(h.worldId).first,
          state: state,
          transcript: const <Message>[],
          playerInput: '我推开门。',
        ));
    final StorySettings cacheSettings =
        story.settings.copyWith(contextLayoutMode: ContextLayoutMode.cacheFriendly);
    final CompiledPrompt a = compile(
      StoryState(<String, Object?>{
        'scene': <String, Object?>{'location': '码头'},
      }, revision: 1),
      cacheSettings,
    );
    final CompiledPrompt b = compile(
      StoryState(<String, Object?>{
        'scene': <String, Object?>{'location': '仓库'},
      }, revision: 2),
      cacheSettings,
    );
    expect(a.trace.prefixHash, b.trace.prefixHash,
        reason: 'cacheFriendly 下状态变化不应使静态前缀失效');
    expect(a.messages.first.content, isNot(contains('当前世界状态（v1）')),
        reason: '易变状态快照应移到转录之后而非静态前缀');
    expect(b.messages.map((PromptMessage m) => m.content).join('\n'),
        contains('当前世界状态（v2）'));
    expect(b.messages.last.role, 'user');
    expect(b.messages.last.content, contains('我推开门。'));

    final CompiledPrompt defA = compile(
      StoryState(<String, Object?>{
        'scene': <String, Object?>{'location': '码头'},
      }, revision: 1),
      story.settings,
    );
    final CompiledPrompt defB = compile(
      StoryState(<String, Object?>{
        'scene': <String, Object?>{'location': '仓库'},
      }, revision: 2),
      story.settings,
    );
    expect(defA.trace.prefixHash, isNot(defB.trace.prefixHash),
        reason: '默认布局保持旧行为，状态仍在静态前缀');
  });

  test('contextLayoutMode 默认保持旧行为，可序列化；cacheFriendly 不破坏前缀', () {
    final StorySettings defaults = StorySettings.defaults;
    expect(defaults.contextLayoutMode, ContextLayoutMode.defaultLayout);
    expect(defaults.characterIntakeMode, CharacterIntakeMode.ask);
    expect(defaults.enableCritic, isFalse);
    final StorySettings cache = defaults.copyWith(contextLayoutMode: ContextLayoutMode.cacheFriendly);
    final StorySettings back = StorySettings.fromJson(cache.toJson());
    expect(back.contextLayoutMode, ContextLayoutMode.cacheFriendly);
    final StorySettings unknown = StorySettings.fromJson(<String, Object?>{
      'contextLayoutMode': 'future-mode',
      'characterIntakeMode': 'unknown',
    });
    expect(unknown.contextLayoutMode, ContextLayoutMode.defaultLayout);
    expect(unknown.characterIntakeMode, CharacterIntakeMode.ask);
  });

  test('预算紧张时永不裁剪玩家输入，降级只丢弃可选上下文', () {
    final _H h = _build(AppDatabase.inMemory());
    addTearDown(h.db.close);
    final Story story = h.rt.stories.byId(h.storyId)!;
    final World world = h.rt.worlds.byId(h.worldId)!;
    final String longInput = '玩家输入必须完整保留。' * 12;
    final CompiledPrompt prompt = const ContextCompiler().compile(CompileRequest(
      story: story.copyWith(settings: const StorySettings(maxContextTokens: 400, reservedOutputTokens: 120)),
      world: world,
      characters: h.rt.worlds.characters(h.worldId),
      persona: h.rt.worlds.personas(h.worldId).first,
      state: StoryState.empty(),
      transcript: <Message>[
        for (int i = 1; i <= 30; i += 1)
          Message(
            id: 'm$i',
            storyId: h.storyId,
            branchId: h.branchId,
            seq: i,
            role: i.isEven ? MessageRole.narrator : MessageRole.user,
            content: '很长的历史消息 $i：${'雨夜码头。' * 20}',
            createdAt: _t0,
          ),
      ],
      playerInput: longInput,
    ));
    expect(prompt.messages.last.content, contains(longInput),
        reason: '玩家输入必须完整出现在最后一条 user 消息');
    expect(prompt.trace.entries.any((TraceEntry e) => e.section == ContextSection.transcript && e.decision != BlockDecision.kept),
        isTrue,
        reason: '预算紧张时只裁剪/丢弃转录等可选上下文');
    final TurnPlan plan = SceneManager.planTurn(
      snapshot: SceneSnapshot(
        storyId: h.storyId,
        branchId: h.branchId,
        stateRevision: 0,
      ),
      settings: story.settings,
    );
    expect(plan.degradeStrategy.last, 'never_trim_player_input');
    expect(prompt.trace.warnings.any((String w) => w.contains('nearly full')), isTrue,
        reason: '接近预算上限应在 trace.warnings 中可见');
    final GenerationTrace noted = prompt.trace.withWarning('context degraded to 200 tokens to fit provider window');
    expect(noted.warnings.any((String w) => w.contains('context degraded')), isTrue);
    final GenerationTrace again = noted.withWarning('context degraded to 200 tokens to fit provider window');
    expect(again.warnings.where((String w) => w.contains('context degraded')).length, 1,
        reason: '同一条降级警告不应重复堆积');
  });
}
