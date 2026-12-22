// RP-OS 第二层：Action 契约、Scene/TurnPlan 纯逻辑、世界大纲指导故事大纲。
import 'dart:convert';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/context/context_compiler.dart';
import 'package:aster_rp/core/domain/action.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/outline.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/state_patch.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/turn.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/outline_service.dart';
import 'package:aster_rp/core/services/scene_manager.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/core/services/turn_orchestrator.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';

class _Ids {
  int _n = 0;
  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

final DateTime _t0 = DateTime.utc(2026, 12, 2, 9);

class _Adapter implements TextAdapter {
  _Adapter({this.completeText = ''});
  String completeText;
  int completeCalls = 0;
  final List<GenerationRequest> completeRequests = <GenerationRequest>[];

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    yield const GenerationChunk(delta: '正文。');
    yield const GenerationChunk(done: true, finishReason: 'stop');
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    completeCalls += 1;
    completeRequests.add(request);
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
  _H(this.db, this.rt, this.adapter, this.worldId, this.storyId, this.branchId);
  final AppDatabase db;
  final AppRuntime rt;
  final _Adapter adapter;
  final String worldId;
  final String storyId;
  final String branchId;
}

class _ScriptedStreamAdapter implements TextAdapter {
  _ScriptedStreamAdapter(this.text);
  final String text;

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    yield GenerationChunk(delta: text);
    yield const GenerationChunk(
      done: true,
      finishReason: 'stop',
      usage: TokenUsage(promptTokens: 50, completionTokens: 20),
    );
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async => GenerationResult(
        text: text,
        finishReason: 'stop',
        model: request.model,
        usage: const TokenUsage(promptTokens: 50, completionTokens: 20),
      );

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {}
}

const String _worldOutline = '第一阶段：雨夜命案；第二阶段：码头工会的秘密；第三阶段：真凶浮现。';

_H _build(AppDatabase db, {String worldOutline = _worldOutline, _Adapter? adapter}) {
  final _Adapter a = adapter ?? _Adapter(completeText: '大纲文本');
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
    extra: worldOutline.isEmpty
        ? const <String, Object?>{}
        : <String, Object?>{'outlineTemplate': worldOutline},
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
    goals: const <String>['查明码头命案'],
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
      settings: const StorySettings(awayCharacterIds: <String>['c-new']),
    ),
    Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: _t0),
  );
  rt.states.insertSnapshot(
    id: rt.newId(),
    storyId: storyId,
    branchId: branchId,
    version: 0,
    seq: 0,
    state: StoryState(<String, Object?>{'scene': <String, Object?>{'location': '码头'}}),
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
    rt.stories.byId(storyId)!.settings.copyWith(providerId: providerId, modelId: 'fake-1'),
  );
  rt.auth.setGrant(
    storyId: storyId,
    providerId: providerId,
    category: DataCategory.chat,
    allowed: true,
    at: _t0,
  );
  return _H(db, rt, a, worldId, storyId, branchId);
}

void main() {
  group('ActionRegistry 契约', () {
    final ActionContext ctx = ActionContext(
      state: StoryState.empty(),
      prose: '雨夜里，林合推开了仓库的门。',
      baseRevision: 0,
      cast: <Character>[],
    );

    test('state.patch 解析/校验；坏路径拒绝', () {
      final ActionRegistry registry = ActionRegistry();
      final ActionProposal? ok = registry.parseBlock(
        tag: 'state',
        block: '{"ops":[{"kind":"set","path":"scene.weather","value":"雨","evidence":"雨夜"}]}',
        ctx: ctx,
      );
      expect(ok!.accepted, isTrue);
      expect((ok.validation.payload! as StatePatch).ops.length, 1);
      final ActionProposal? bad = registry.parseBlock(
        tag: 'state',
        block: '{"ops":[{"kind":"set","path":"bad path","value":"x"}]}',
        ctx: ctx,
      );
      expect(bad!.accepted, isFalse);
      expect(bad.traceReason, 'invalid_path');
    });

    test('cast.propose 解析/校验，证据不符被拒', () {
      final ActionRegistry registry = ActionRegistry();
      final ActionProposal? ok = registry.parseBlock(
        tag: 'cast',
        block: '{"create":[{"name":"周沉","evidence":"林合推开了仓库的门"}]}',
        ctx: ctx,
      );
      expect(ok!.accepted, isTrue);
      final ActionProposal? bad = registry.parseBlock(
        tag: 'cast',
        block: '{"create":[{"name":"周沉","evidence":"正文里没有这句话"}]}',
        ctx: ctx,
      );
      expect(bad!.accepted, isFalse);
      expect(bad.validation.issues.any((ActionIssue i) => i.code == 'evidence_mismatch'), isTrue);
      expect(registry.parseBlock(tag: 'unknown', block: '{}', ctx: ctx), isNull);
    });

    test('outline.report 解析/校验', () {
      final ActionRegistry registry = ActionRegistry();
      final ActionProposal? ok = registry.parseBlock(
        tag: 'outline',
        block: '{"done":[1,"2",99]}',
        ctx: ctx,
      );
      expect(ok!.accepted, isTrue);
      expect(ok.validation.payload, <int>[1, 2, 99]);
      final ActionProposal? bad = registry.parseBlock(tag: 'outline', block: '{broken', ctx: ctx);
      expect(bad!.accepted, isFalse);
    });
  });

  group('SceneSnapshot / TurnPlan / SceneManager', () {
    test('快照：在场/离场/大纲/阶段/世界大纲', () {
      final _H h = _build(AppDatabase.inMemory());
      addTearDown(h.db.close);
      final StorySession session = StorySession(h.rt, story: h.rt.stories.byId(h.storyId)!)..load();
      final List<Character> cast = h.rt.worlds.characters(h.worldId);
      final SceneSnapshot snap = SceneManager.snapshot(
        story: session.story,
        branchId: h.branchId,
        state: session.state,
        cast: cast,
        activeSpeaker: cast.firstWhere((Character c) => c.id == 'c-core'),
        outlineNodes: <OutlineNode>[
          OutlineNode(
            id: 'n1',
            storyId: 's',
            position: 0,
            createdAt: _t0,
            title: '开端',
            detail: '雨夜',
            status: OutlineNodeStatus.pending,
            worldRef: '第一阶段',
          ),
        ],
        hasWorldOutline: true,
        replyCount: 0,
      );
      expect(snap.present.map((Character c) => c.id), contains('c-core'));
      expect(snap.away.map((Character c) => c.id), contains('c-new'));
      expect(snap.scene['location'], '码头');
      expect(snap.outlineCurrentTitle, '开端');
      expect(snap.hasWorldOutline, isTrue);
      expect(snap.phase, 'outline');

      final ScenePlan plan = SceneManager.planScene(snap, playerInput: '怎么办？');
      expect(plan.deterministic, isTrue);
      expect(plan.beat, contains('开端'));
      expect(plan.allowedSpeakerIds, contains('c-core'));
      expect(plan.notes.join(), contains('离场角色'));

      final TurnPlan turnPlan = SceneManager.planTurn(
        snapshot: snap,
        settings: session.story.settings,
        useUtilityModel: true,
        enableCritic: true,
        contextBudget: 4000,
      );
      expect(turnPlan.modelTasks, containsAll(<String>['prose', 'utilityExtract', 'summary', 'critic']));
      expect(turnPlan.contextCategories, containsAll(<String>['guardrails', 'stateSnapshot', 'lorebook']));
      expect(turnPlan.contextBudget, 4000);
      expect(turnPlan.degradeStrategy.last, 'never_trim_player_input');
    });

    test('TurnOrchestrator 薄入口暴露同一编排与场景', () {
      final _H h = _build(AppDatabase.inMemory());
      addTearDown(h.db.close);
      final StorySession session = StorySession(h.rt, story: h.rt.stories.byId(h.storyId)!)..load();
      final TurnOrchestrator orchestrator = TurnOrchestrator(session);
      expect(TurnOrchestrator.stages.first, 'prepare');
      expect(TurnOrchestrator.stages.last, 'derive');
      final SceneSnapshot snap = orchestrator.sceneSnapshot();
      expect(snap.storyId, h.storyId);
      expect(snap.branchId, h.branchId);
      final TurnPlan plan = orchestrator.planTurn(snapshot: snap);
      expect(plan.contextCategories, contains('outputContract'));
      expect(plan.contextCategories, contains('stateContract'));
    });
  });

  group('Action 契约写入 trace', () {
    test('state/cast/outline 接受与拒绝原因进入 Turn.traceJson', () async {
      // 用流式脚本：正文 + state + outline + cast
      final _ScriptedStreamAdapter scripted = _ScriptedStreamAdapter(
        '正文。\n'
        '```state\n{"ops":[{"kind":"set","path":"scene.weather","value":"雨","reason":"下雨","evidence":"正文"}]}\n```\n'
        '```outline\n{"done":[1]}\n```\n'
        '```cast\n{"create":[{"name":"阿海","evidence":"正文"}]}\n```',
      );
      final AppRuntime rt = AppRuntime.fromDatabase(
        AppDatabase.inMemory(),
        clock: FixedClock(_t0),
        secrets: MemorySecretStore(),
        newId: _Ids().call,
        textAdapterOverride: (ProviderProfile _) => scripted,
      );
      addTearDown(rt.close);
      final String worldId = rt.newId();
      rt.worlds.upsert(World(
        id: worldId,
        title: '雾港',
        premise: '雨夜',
        setting: '1927',
        rules: '',
        tone: '',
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
        state: StoryState(<String, Object?>{'scene': <String, Object?>{'location': '码头'}}),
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
        rt.stories.byId(storyId)!.settings.copyWith(providerId: providerId, modelId: 'fake-1'),
      );
      rt.auth.setGrant(
        storyId: storyId,
        providerId: providerId,
        category: DataCategory.chat,
        allowed: true,
        at: _t0,
      );
      rt.outlineService.replaceNodes(storyId, const <OutlineNodeDraft>[
        (title: '开端', detail: ''),
      ]);
      final StorySession session = StorySession(rt, story: rt.stories.byId(storyId)!)..load();
      final List<TurnEvent> events = await session.send('我推开门。').toList();
      expect(events.last, isA<TurnCommitted>());
      final Turn turn = rt.turns.recent(branchId, limit: 1).single;
      final Map<String, Object?> trace =
          (jsonDecode(turn.traceJson) as Map).cast<String, Object?>();
      final Map<String, Object?> actions =
          (trace['actions']! as Map).cast<String, Object?>();
      final Map<String, Object?> stateAction =
          (actions['state']! as Map).cast<String, Object?>();
      expect(stateAction['ok'], isTrue);
      expect(stateAction['name'], 'state.patch');
      final Map<String, Object?> castAction =
          (actions['cast']! as Map).cast<String, Object?>();
      expect(castAction['ok'], isTrue);
      expect(castAction['accepted'], <String>['阿海']);
      final Map<String, Object?> outlineAction =
          (actions['outline']! as Map).cast<String, Object?>();
      expect(outlineAction['ok'], isTrue);
      expect(outlineAction['applied'], <int>[1]);
      expect(rt.outlineService.nodes(storyId).single.status, OutlineNodeStatus.done);
    });
  });

  group('世界大纲 → 故事大纲', () {
    test('generateFromWorld：授权/审计、解析 worldRef、坏输出抛 invalidOutput', () async {
      final _H h = _build(
        AppDatabase.inMemory(),
        adapter: _Adapter(
          completeText: '```json\n'
              '[{"title":"雨夜命案","detail":"码头出现尸体","worldRef":"第一阶段：雨夜命案"},'
              '{"title":"工会秘密","detail":"账本失踪","worldRef":"第二阶段：码头工会的秘密"}]\n```',
        ),
      );
      addTearDown(h.db.close);
      final Story story = h.rt.stories.byId(h.storyId)!;
      final List<OutlinePlanNode> plan = await h.rt.outlineService.generateFromWorld(story);
      expect(plan.length, 2);
      expect(plan.first.title, '雨夜命案');
      expect(plan.first.worldRef, contains('第一阶段'));
      expect(h.adapter.completeRequests.single.messages.first.content, contains('世界大纲是上位约束'));
      final List<Map<String, Object?>> audits =
          h.db.query('SELECT * FROM outbound_audit WHERE story_id = ?', <Object?>[h.storyId]);
      expect(audits.length, 1);

      h.adapter.completeText = '不是 JSON';
      h.rt.worlds.upsert(
        h.rt.worlds.byId(h.worldId)!.copyWith(outline: '另一版世界大纲：新的主线。'),
      );
      await expectLater(
        h.rt.outlineService.generateFromWorld(story),
        throwsA(isA<AppException>().having((AppException e) => e.kind, 'kind', FailureKind.invalidOutput)),
      );
    });

    test('worldRef/source 落库、digest 指导语与节点引用、无节点仍为空', () {
      final _H h = _build(AppDatabase.inMemory());
      addTearDown(h.db.close);
      final hService = h.rt.outlineService;
      expect(hService.digest(h.storyId), '');
      hService.replaceNodesFromPlan(h.storyId, const <OutlinePlanNode>[
        OutlinePlanNode(title: '雨夜命案', detail: '尸体', worldRef: '第一阶段'),
        OutlinePlanNode(title: '工会秘密', detail: '账本', worldRef: '第二阶段'),
      ]);
      final List<OutlineNode> nodes = hService.nodes(h.storyId);
      expect(nodes.first.worldRef, '第一阶段');
      expect(nodes.first.source, kOutlineSourceWorld);
      final String digest = hService.digest(h.storyId);
      expect(digest, contains('故事大纲服从世界大纲'));
      expect(digest, contains('世界大纲：第一阶段'));
      hService.appendNodesFromPlan(h.storyId, const <OutlinePlanNode>[
        OutlinePlanNode(title: '真凶', detail: '浮现', worldRef: '第三阶段'),
      ]);
      expect(hService.nodes(h.storyId).length, 3);
      expect(hService.nodes(h.storyId).last.worldRef, '第三阶段');

      hService.setEnabled(h.storyId, false);
      expect(hService.digest(h.storyId), '');
      hService.setEnabled(h.storyId, true);
      h.rt.outlines.deleteNodes(h.storyId);
      expect(hService.digest(h.storyId), '');
    });

    test('generateOutline/generateSequel 带入世界大纲与已完成节点', () async {
      final _H h = _build(AppDatabase.inMemory(), adapter: _Adapter(completeText: '1. 开端：雨夜'));
      addTearDown(h.db.close);
      final Story story = h.rt.stories.byId(h.storyId)!;
      await h.rt.outlineService.generateOutline(story);
      expect(h.adapter.completeRequests.last.messages.first.content, contains('世界大纲是上位约束'));
      h.rt.outlineService.replaceNodes(h.storyId, const <OutlineNodeDraft>[
        (title: '开端', detail: ''),
        (title: '调查', detail: ''),
      ]);
      final OutlineNode first = h.rt.outlineService.nodes(h.storyId).first;
      h.rt.outlineService.setStatus(first.id, OutlineNodeStatus.done, atSeq: 2);
      await h.rt.outlineService.generateSequel(story);
      final String sequelPrompt = h.adapter.completeRequests.last.messages.first.content;
      expect(sequelPrompt, contains('世界大纲（上位约束'));
      expect(sequelPrompt, contains('已完成节点：1.开端'));
    });

    test('aiSplitPlan 兼容可选 worldRef；旧 aiSplit 仍返回 draft', () async {
      final _H h = _build(
        AppDatabase.inMemory(),
        adapter: _Adapter(
          completeText: '[{"title":"甲","detail":"一"},{"title":"乙","detail":"二","worldRef":"第一阶段"}]',
        ),
      );
      addTearDown(h.db.close);
      final Story story = h.rt.stories.byId(h.storyId)!;
      final List<OutlinePlanNode> plan = await h.rt.outlineService.aiSplitPlan(story, '原文');
      expect(plan.length, 2);
      expect(plan.first.worldRef, '');
      expect(plan.last.worldRef, '第一阶段');
      final List<OutlineNodeDraft> legacy = await h.rt.outlineService.aiSplit(story, '原文');
      expect(legacy.map((OutlineNodeDraft d) => d.title), <String>['甲', '乙']);
    });

    test('编译器：无故事大纲但有世界大纲时注入世界大纲引导；有大纲时不注入', () {
      final _H h = _build(AppDatabase.inMemory());
      addTearDown(h.db.close);
      final Story story = h.rt.stories.byId(h.storyId)!;
      final World world = h.rt.worlds.byId(h.worldId)!;
      CompiledPrompt compile({String outline = ''}) => const ContextCompiler().compile(CompileRequest(
            story: story,
            world: world,
            characters: h.rt.worlds.characters(h.worldId),
            persona: h.rt.worlds.personas(h.worldId).first,
            state: StoryState.empty(),
            transcript: const <Message>[],
            playerInput: '我推开门。',
            outlineDigest: outline,
          ));
      final CompiledPrompt guided = compile();
      expect(guided.messages.first.content, contains('【世界大纲引导】'));
      expect(guided.messages.first.content, isNot(contains('【无大纲叙事引导】')));
      expect(
        guided.trace.entries.any((TraceEntry e) => e.source == 'outline.world'),
        isTrue,
      );
      final CompiledPrompt outlined = compile(outline: '【故事大纲】共 1 个节点…\n→ 当前节点 [1] 开端');
      expect(outlined.messages.first.content, isNot(contains('【世界大纲引导】')));
      expect(outlined.messages.first.content, isNot(contains('【无大纲叙事引导】')));
    });

    test('无世界大纲时仍走通用无大纲引导', () {
      final _H h = _build(AppDatabase.inMemory(), worldOutline: '');
      addTearDown(h.db.close);
      final Story story = h.rt.stories.byId(h.storyId)!;
      final World world = h.rt.worlds.byId(h.worldId)!;
      final CompiledPrompt prompt = const ContextCompiler().compile(CompileRequest(
        story: story,
        world: world,
        characters: h.rt.worlds.characters(h.worldId),
        persona: h.rt.worlds.personas(h.worldId).first,
        state: StoryState.empty(),
        transcript: const <Message>[],
        playerInput: '我推开门。',
      ));
      expect(prompt.messages.first.content, contains('【无大纲叙事引导】'));
      expect(prompt.messages.first.content, isNot(contains('【世界大纲引导】')));
    });
  });
}
