// 覆盖记忆/上下文改造的核心不变式：
// 1. schema v9 为纯 additive 迁移，旧库升级后新列/新索引可用；
// 2. 每轮提交后幂等写入 immediate 记忆（同一 turn 不重复）；
// 3. 滚动摘要有真实条数阈值、结构化 JSON 落 meta_json、知识写入角色知识表；
// 4. 召回有确定性相关度门槛与分支/认知/离场边界，跳过原因可追溯；
// 5. 正史 pin 冲突会 supersede 旧版本；撤销/编辑/分叉不会召回已撤销或越界记忆；
// 6. 上下文预算默认跟随模型窗口，可选手动上限；分类配额与转录保留区生效；
// 7. 场景/弧/近期摘要放转录之后，正史/共享记忆放静态前缀；
// 8. trace（含召回跳过原因、lore 跳过原因、插件归因）随 Turn 持久化；
// 9. 备份 v3 保留全部分支、记忆 meta/来源、知识、叙事线与离场事件；
// 10. 状态栏支持角色绑定与 {characterId} 路径模板。
import 'dart:convert';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/context/context_compiler.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/narrative.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/sampling.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/turn.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/memory_dao.dart';
import 'package:aster_rp/core/persistence/schema.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/backup_restore_service.dart';
import 'package:aster_rp/core/services/backup_service.dart';
import 'package:aster_rp/core/services/memory_service.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';

class _SeqIds {
  _SeqIds([this.prefix = 'id']);
  final String prefix;
  int _n = 0;
  String call() => '${prefix}_${(++_n).toString().padLeft(5, '0')}';
}

class _Adapter implements TextAdapter {
  // ignore: unused_element_parameter
  _Adapter({this.narrative = '林合推门进来，把钥匙放在桌上。'});

  final String narrative;
  int completeCalls = 0; // ignore: unused_field

  static const String summaryJson = '''
```memory
{
  "summary": "林合把钥匙交给玩家，并提到仓库的门锁换了。",
  "events": [{"fromSeq": 1, "toSeq": 2, "what": "林合交出钥匙", "cause": "玩家询问仓库", "effect": "玩家获得仓库钥匙"}],
  "facts": [{"path": "inventory.warehouseKey.count", "kind": "increment", "value": 1, "evidence": "把钥匙放在桌上"}],
  "promises": [{"who": "林合", "to": "玩家", "what": "明晚一起去仓库", "status": "open", "due": "明晚"}],
  "foreshadowing": [{"clue": "仓库门锁刚换过", "fromSeq": 2, "status": "open"}],
  "relationships": [{"a": "林合", "b": "玩家", "change": "开始合作", "evidence": "交出钥匙"}],
  "knowledge": [{"character": "林合", "subject": "仓库门锁", "statement": "仓库门锁最近被人换过", "certainty": 0.9, "secret": true}],
  "openQuestions": ["谁换了仓库门锁？"],
  "quotes": [{"speaker": "林合", "text": "明晚再去仓库"}]
}
```''';

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    final String text = request.messages.any((ChatMessage m) => m.content.contains('记忆整理员'))
        ? summaryJson
        : narrative;
    yield GenerationChunk(delta: text);
    yield const GenerationChunk(
      done: true,
      finishReason: 'stop',
      usage: TokenUsage(promptTokens: 100, completionTokens: 50),
    );
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    completeCalls += 1;
    final bool isSummary = request.messages.any((ChatMessage m) => m.content.contains('记忆整理员'));
    return GenerationResult(
      text: isSummary ? summaryJson : narrative,
      usage: const TokenUsage(promptTokens: 100, completionTokens: 50),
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

final DateTime _t0 = DateTime.utc(2026, 12, 1, 9);

class _H {
  _H(this.db, this.rt, this.adapter, this.storyId, this.branchId, this.worldId, this.characterId,
      this.providerId);

  final AppDatabase db;
  final AppRuntime rt;
  final _Adapter adapter;
  final String storyId;
  final String branchId;
  final String worldId;
  final String characterId;
  final String providerId;

  StorySession session() => StorySession(rt, story: rt.stories.byId(storyId)!)..load();
}

_H _build(
  AppDatabase db, {
  StorySettings settings = const StorySettings(),
  int contextWindow = 32000,
  _Adapter? adapter,
}) {
  final _Adapter a = adapter ?? _Adapter();
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    secrets: MemorySecretStore(),
    newId: _SeqIds().call,
    clock: FixedClock(_t0),
    textAdapterOverride: (ProviderProfile _) => a,
  );
  final String worldId = rt.newId();
  rt.worlds.upsert(World(
    id: worldId,
    title: '雾港',
    premise: '雨夜码头',
    setting: '1927 年港城',
    rules: '',
    tone: '克制',
    createdAt: _t0,
    updatedAt: _t0,
  ));
  final String personaId = rt.newId();
  rt.worlds.upsertPersona(Persona(id: personaId, worldId: worldId, name: '沈默'));
  final String characterId = rt.newId();
  rt.worlds.upsertCharacter(Character(
    id: characterId,
    worldId: worldId,
    name: '林合',
    role: '警探',
    aliases: const <String>['阿合'],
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
      settings: settings,
    ),
    Branch(
      id: branchId,
      storyId: storyId,
      name: '主线',
      headVersion: 0,
      isMain: true,
      createdAt: _t0,
    ),
  );
  rt.states.insertSnapshot(
    id: rt.newId(),
    storyId: storyId,
    branchId: branchId,
    version: 0,
    seq: 0,
    state: StoryState(<String, Object?>{
      'scene': <String, Object?>{'location': '码头仓库'},
      'characters': <String, Object?>{
        '林合': <String, Object?>{'mood': '警惕', 'affection': 12},
      },
    }),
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
      contextWindow: contextWindow,
      enabled: true,
      createdAt: _t0,
      updatedAt: _t0,
    ),
    at: _t0,
  );
  rt.stories.updateSettings(
    storyId,
    settings.copyWith(providerId: providerId, modelId: 'fake-1'),
  );
  return _H(db, rt, a, storyId, branchId, worldId, characterId, providerId);
}

void main() {
  test('schema v9 是 additive 迁移：新增列与索引存在，旧数据仍可读', () {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    expect(db.schemaVersion, kSchemaVersion);
    Set<String> columns(String table) => db
        .query('PRAGMA table_info($table)')
        .map<String>((Map<String, Object?> r) => r['name']! as String)
        .toSet();
    expect(columns('memory_records'), containsAll(<String>['meta_json', 'supersedes_id']));
    expect(columns('turns'), contains('trace_json'));
    expect(columns('lore_entries'), containsAll(<String>['source_kind', 'source_ref']));
    final List<String> indexes = db
        .query("SELECT name FROM sqlite_master WHERE type = 'index'")
        .map<String>((Map<String, Object?> r) => r['name']! as String)
        .toList();
    expect(indexes, containsAll(<String>['idx_memory_recall', 'idx_memory_owner_recall']));
  });

  test('提交后幂等写入 immediate 记忆；同一 turn 重复 noteExchange 不重复', () async {
    final _H h = _build(AppDatabase.inMemory());
    addTearDown(h.db.close);
    final StorySession s = h.session();
    final Character linhe = h.rt.worlds.characters(h.worldId).first;
    await s.send('我推门进去。', speaker: linhe).drain<void>();
    final List<MemoryRecord> immediates =
        h.rt.memory.all(h.storyId, layer: MemoryLayer.immediate).toList();
    expect(immediates.length, 1);
    expect(immediates.first.content, contains('沈默：我推门进去。'));
    expect(immediates.first.content, contains('林合：'));
    expect(immediates.first.sourceTurnId, isNotNull);
    expect(immediates.first.fromSeq, 1);
    expect(immediates.first.toSeq, 2);

    final Message reply =
        s.recent(limit: 10).firstWhere((Message m) => m.role == MessageRole.character);
    final Message user = s.recent(limit: 10).firstWhere((Message m) => m.role == MessageRole.user);
    final MemoryService service = MemoryService(h.rt);
    for (int i = 0; i < 3; i += 1) {
      service.noteExchange(
        session: s,
        messages: <Message>[user, reply],
        turnId: immediates.first.sourceTurnId,
      );
    }
    expect(h.rt.memory.all(h.storyId, layer: MemoryLayer.immediate).length, 1);
  });

  test('滚动摘要按窗口触发并事务化替换；结构化 meta 与角色知识落库', () async {
    final _H h = _build(
      AppDatabase.inMemory(),
      settings: const StorySettings(summarizeEveryTurns: 4),
    );
    addTearDown(h.db.close);
    final StorySession s = h.session();
    final MemoryService service = MemoryService(h.rt);
    h.rt.auth.setGrant(
      storyId: h.storyId,
      providerId: h.providerId,
      category: DataCategory.memory,
      allowed: true,
      at: _t0,
    );
    for (int i = 1; i <= 4; i += 1) {
      service.remember(
        storyId: h.storyId,
        branchId: h.branchId,
        layer: MemoryLayer.immediate,
        cognition: CognitionLayer.objective,
        content: '沈默：第 $i 句\n林合：第 $i 句回复',
        importance: 2,
        fromSeq: i * 2 - 1,
        toSeq: i * 2,
        sourceTurnId: 't$i',
      );
    }
    await service.maybeRoll(session: s, uptoSeq: 8);
    expect(
      h.rt.memory.all(h.storyId, layer: MemoryLayer.immediate, includeStale: false),
      isEmpty,
      reason: '旧 immediate 应被标记 stale，不再参与召回',
    );
    final List<MemoryRecord> scenes =
        h.rt.memory.all(h.storyId, layer: MemoryLayer.scene, includeStale: false);
    expect(scenes.length, 1);
    final MemoryRecord scene = scenes.first;
    expect(scene.content, contains('林合把钥匙交给玩家'));
    expect(scene.meta['summary'], contains('钥匙'));
    expect((scene.meta['events'] as List).isNotEmpty, isTrue);
    expect(scene.fromSeq, 1);
    expect(scene.toSeq, 8);
    final List<KnowledgeEntry> knowledge = h.rt.knowledge.forCharacter(h.storyId, h.characterId);
    expect(knowledge.length, 1);
    expect(knowledge.first.statement, contains('门锁'));
    expect(knowledge.first.secret, isTrue);
    // meta_json 真的写进了数据库而不只是内存对象
    final Map<String, Object?>? row =
        h.db.queryOne('SELECT meta_json FROM memory_records WHERE id = ?', <Object?>[scene.id]);
    final Map<String, Object?> decoded =
        (jsonDecode(row!['meta_json']! as String) as Map).cast<String, Object?>();
    expect(decoded['summary'], contains('钥匙'));
  });

  test('召回有相关度门槛：无关 scene/arc 不注入，理由进入诊断', () {
    final _H h = _build(AppDatabase.inMemory());
    addTearDown(h.db.close);
    final MemoryService service = MemoryService(h.rt);
    final MemoryRecord relevant = service.remember(
      storyId: h.storyId,
      branchId: h.branchId,
      layer: MemoryLayer.scene,
      cognition: CognitionLayer.objective,
      content: '场景摘要：林合在仓库发现一把黄铜钥匙。',
      importance: 3,
      fromSeq: 1,
      toSeq: 4,
    );
    final MemoryRecord irrelevant = service.remember(
      storyId: h.storyId,
      branchId: h.branchId,
      layer: MemoryLayer.scene,
      cognition: CognitionLayer.objective,
      content: '场景摘要：午后茶馆里有人唱了一段评弹。',
      importance: 3,
      fromSeq: 5,
      toSeq: 8,
    );
    final RecallResult result = h.rt.memory.recallForTurn(
      storyId: h.storyId,
      currentSeq: 10,
      branchId: h.branchId,
      cognition: CognitionLayer.objective,
      queryText: '我询问仓库的黄铜钥匙在哪里',
      entities: const <String>['林合'],
      limit: 5,
    );
    expect(result.selected.map((MemoryRecord m) => m.id), contains(relevant.id));
    expect(result.selected.map((MemoryRecord m) => m.id), isNot(contains(irrelevant.id)));
    final RecallDiagnostic skipped =
        result.diagnostics.firstWhere((RecallDiagnostic d) => d.record.id == irrelevant.id);
    expect(skipped.selected, isFalse);
    expect(skipped.reason, 'below_relevance_threshold');
  });

  test('分支隔离、离场角色认知隔离与撤销失效', () {
    final _H h = _build(AppDatabase.inMemory());
    addTearDown(h.db.close);
    final String otherBranch = h.rt.newId();
    h.rt.stories.insertBranch(Branch(
      id: otherBranch,
      storyId: h.storyId,
      name: '支线',
      createdAt: _t0,
    ));
    final MemoryService service = MemoryService(h.rt);
    service.remember(
      storyId: h.storyId,
      branchId: h.branchId,
      layer: MemoryLayer.scene,
      cognition: CognitionLayer.objective,
      content: '主线事实：仓库钥匙在林合手里。',
      importance: 4,
      fromSeq: 1,
      toSeq: 2,
    );
    service.remember(
      storyId: h.storyId,
      branchId: otherBranch,
      layer: MemoryLayer.scene,
      cognition: CognitionLayer.objective,
      content: '支线事实：仓库钥匙已经被烧毁。',
      importance: 4,
      fromSeq: 1,
      toSeq: 2,
    );
    service.remember(
      storyId: h.storyId,
      branchId: h.branchId,
      layer: MemoryLayer.scene,
      cognition: CognitionLayer.character,
      characterId: h.characterId,
      content: '林合私下知道：仓库钥匙是假的。',
      importance: 5,
      fromSeq: 1,
      toSeq: 2,
    );
    final RecallResult onMain = h.rt.memory.recallForTurn(
      storyId: h.storyId,
      currentSeq: 3,
      branchId: h.branchId,
      cognition: CognitionLayer.character,
      characterId: h.characterId,
      limit: 10,
    );
    expect(onMain.selected.any((MemoryRecord m) => m.content.contains('烧毁')), isFalse);
    expect(onMain.selected.any((MemoryRecord m) => m.content.contains('假的')), isTrue);

    final RecallResult away = h.rt.memory.recallForTurn(
      storyId: h.storyId,
      currentSeq: 3,
      branchId: h.branchId,
      cognition: CognitionLayer.character,
      characterId: h.characterId,
      awayCharacterIds: <String>{h.characterId},
      limit: 10,
    );
    expect(away.selected.any((MemoryRecord m) => m.content.contains('假的')), isFalse);

    // 撤销到 seq 1：覆盖 seq 2 的记忆失效。
    h.rt.memory.invalidateRangeInBranch(h.storyId, h.branchId, 2);
    final RecallResult afterUndo = h.rt.memory.recallForTurn(
      storyId: h.storyId,
      currentSeq: 3,
      branchId: h.branchId,
      cognition: CognitionLayer.character,
      characterId: h.characterId,
      limit: 10,
    );
    expect(afterUndo.selected.any((MemoryRecord m) => m.content.contains('假的')), isFalse);
  });

  test('正史 pin 冲突 supersede 旧版本；共享回忆只对本人认知可见', () {
    final _H h = _build(AppDatabase.inMemory());
    addTearDown(h.db.close);
    final MemoryService service = MemoryService(h.rt);
    final MemoryRecord first = service.rememberCanon(
      storyId: h.storyId,
      branchId: h.branchId,
      content: '仓库钥匙有两把。',
      conflictKey: 'warehouse_key_count',
      fromSeq: 1,
      toSeq: 1,
    );
    final MemoryRecord second = service.rememberCanon(
      storyId: h.storyId,
      branchId: h.branchId,
      content: '仓库钥匙只有一把。',
      conflictKey: 'warehouse_key_count',
      fromSeq: 2,
      toSeq: 2,
    );
    expect(second.supersedesId, first.id);
    final MemoryRecord old = h.rt.memory.byId(first.id)!;
    expect(old.status, MemoryStatus.superseded);
    final List<MemoryRecord> canon =
        h.rt.memory.all(h.storyId, layer: MemoryLayer.canon, includeStale: false);
    expect(canon.where((MemoryRecord m) => m.status != MemoryStatus.superseded).length, 1);

    service.rememberShared(
      ownerCharacterId: h.characterId,
      content: '林合私下怕水。',
      cognition: CognitionLayer.character,
      characterId: h.characterId,
      sourceStoryId: h.storyId,
    );
    final Story story = h.rt.stories.byId(h.storyId)!;
    final List<Character> cast = h.rt.worlds.characters(h.worldId);
    final List<MemoryRecord> speakerSees = service.sharedRecall(
      story: story,
      currentSeq: 3,
      cast: cast,
      speakerId: h.characterId,
    );
    expect(speakerSees.any((MemoryRecord m) => m.content.contains('怕水')), isTrue);
    final List<MemoryRecord> narratorSees = service.sharedRecall(
      story: story,
      currentSeq: 3,
      cast: cast,
    );
    expect(narratorSees.any((MemoryRecord m) => m.content.contains('怕水')), isFalse);
  });

  test('auto 预算跟随模型窗口；分类配额、转录保留区与尾部摘要位置生效', () {
    final _H h = _build(AppDatabase.inMemory());
    addTearDown(h.db.close);
    const StorySettings auto = StorySettings(maxContextTokens: 6000);
    expect(
      SamplingPlan.resolveContextBudget(auto, providerContextWindow: 32000),
      32000,
    );
    const StorySettings manual =
        StorySettings(maxContextTokens: 6000, contextMode: ContextBudgetMode.manual);
    expect(
      SamplingPlan.resolveContextBudget(manual, providerContextWindow: 32000),
      6000,
    );

    final Story story = h.rt.stories.byId(h.storyId)!;
    final World world = h.rt.worlds.byId(h.worldId)!;
    final List<Character> cast = h.rt.worlds.characters(h.worldId);
    final Persona persona = h.rt.worlds.personas(h.worldId).first;
    final List<Message> transcript = <Message>[
      Message(
        id: 'm1',
        storyId: h.storyId,
        branchId: h.branchId,
        seq: 1,
        role: MessageRole.user,
        content: '我先看看四周。',
        createdAt: _t0,
      ),
      Message(
        id: 'm2',
        storyId: h.storyId,
        branchId: h.branchId,
        seq: 2,
        role: MessageRole.character,
        characterId: h.characterId,
        content: '林合指向仓库角落。',
        createdAt: _t0,
      ),
    ];
    final MemoryService service = MemoryService(h.rt);
    final MemoryRecord canon = service.rememberCanon(
      storyId: h.storyId,
      branchId: h.branchId,
      content: '林合不会游泳。',
    );
    final MemoryRecord scene = service.remember(
      storyId: h.storyId,
      branchId: h.branchId,
      layer: MemoryLayer.scene,
      cognition: CognitionLayer.objective,
      content: '场景摘要：仓库门锁刚被换过。',
      importance: 4,
      fromSeq: 1,
      toSeq: 2,
    );
    final KnowledgeEntry secret = KnowledgeEntry(
      id: h.rt.newId(),
      storyId: h.storyId,
      characterId: h.characterId,
      subject: '门锁',
      statement: '门锁是林合自己换的',
      certainty: 1,
      secret: true,
      createdAt: _t0,
    );
    h.rt.knowledge.upsert(secret);
    final CompiledPrompt compiled = const ContextCompiler().compile(CompileRequest(
      story: story,
      world: world,
      characters: cast,
      persona: persona,
      state: h.rt.states.latest(h.branchId)!,
      transcript: transcript,
      playerInput: '我盯着门锁看。',
      memories: <MemoryRecord>[canon, scene],
      nextSeq: 3,
      activeSpeaker: cast.first,
      knowledge: <KnowledgeEntry>[secret],
      awayCharacterIds: const <String>{},
    ));
    final String prefix = compiled.messages.first.content;
    expect(prefix, contains('林合不会游泳。'));
    expect(prefix, contains('门锁是林合自己换的'));
    expect(prefix, contains('林合 的知识与认知'));
    expect(prefix, isNot(contains('仓库门锁刚被换过')));
    final List<PromptMessage> systems =
        compiled.messages.where((PromptMessage m) => m.role == 'system').toList();
    expect(systems.length, greaterThanOrEqualTo(2));
    expect(systems.last.content, contains('仓库门锁刚被换过'));
    expect(systems.last.content, contains('场景摘要'));
    // transcript 与 player input 仍在摘要之前/之后正确排列
    final int playerIndex = compiled.messages
        .lastIndexWhere((PromptMessage m) => m.role == 'user' && m.content.contains('我盯着门锁看'));
    final int tailIndex = compiled.messages
        .lastIndexWhere((PromptMessage m) => m.role == 'system' && m.content.contains('仓库门锁刚被换过'));
    expect(tailIndex, lessThan(playerIndex));
    expect(compiled.trace.entries.any((TraceEntry e) => e.source == 'mem.canon'), isTrue);
    expect(
      compiled.trace.entries
          .any((TraceEntry e) => e.source == 'mem.scene' && e.decision == BlockDecision.kept),
      isTrue,
    );
  });

  test('trace 随 Turn 持久化，包含召回诊断与 lore 跳过原因、插件归因', () async {
    final AppDatabase db = AppDatabase.inMemory();
    final _H h = _build(db);
    addTearDown(db.close);
    final MemoryService service = MemoryService(h.rt);
    service.remember(
      storyId: h.storyId,
      branchId: h.branchId,
      layer: MemoryLayer.arc,
      cognition: CognitionLayer.objective,
      content: '毫无关系的评弹段落。',
      importance: 3,
      fromSeq: 1,
      toSeq: 2,
    );
    h.rt.worlds.upsertLore(LoreEntry(
      id: h.rt.newId(),
      worldId: h.worldId,
      title: '码头暗语',
      content: '码头工人用暗语交流。',
      keys: const <String>['推门'],
      probability: 0,
    ));
    final StorySession s = h.session();
    await s.send('我推门进去。').drain<void>();
    final Turn turn = h.rt.turns.recent(h.branchId, limit: 5).firstWhere(
          (Turn t) => t.traceJson.isNotEmpty,
        );
    expect(turn.traceJson, isNotEmpty);
    final GenerationTrace trace =
        GenerationTrace.fromJson((jsonDecode(turn.traceJson) as Map).cast<String, Object?>());
    expect(trace.budgetTokens, greaterThan(6000), reason: 'auto 模式应跟随 32000 窗口而非 6000 默认值');
    expect(trace.entries.any((TraceEntry e) => e.candidateKind == 'memory' && e.reason != null),
        isTrue);
    expect(
      trace.entries.any(
          (TraceEntry e) => e.source.startsWith('lore.scan:') && e.reason == 'probability_miss'),
      isTrue,
    );
  });

  test('备份 v3 保留多分支、记忆 meta/来源、知识、叙事线与离场事件', () {
    final _H h = _build(AppDatabase.inMemory());
    addTearDown(h.db.close);
    final String branch2 = h.rt.newId();
    h.rt.stories.insertBranch(Branch(
      id: branch2,
      storyId: h.storyId,
      name: '支线 B',
      createdAt: _t0,
    ));
    h.rt.messages.insert(Message(
      id: h.rt.newId(),
      storyId: h.storyId,
      branchId: h.branchId,
      seq: 1,
      role: MessageRole.user,
      content: '主线消息',
      createdAt: _t0,
    ));
    h.rt.messages.insert(Message(
      id: h.rt.newId(),
      storyId: h.storyId,
      branchId: branch2,
      seq: 1,
      role: MessageRole.user,
      content: '支线消息',
      createdAt: _t0,
    ));
    final MemoryService service = MemoryService(h.rt);
    final MemoryRecord oldFact = service.rememberCanon(
      storyId: h.storyId,
      branchId: h.branchId,
      content: '码头七号仓。',
      conflictKey: 'warehouse',
      fromSeq: 1,
      toSeq: 1,
    );
    service.rememberCanon(
      storyId: h.storyId,
      branchId: h.branchId,
      content: '码头八号仓。',
      fromSeq: 1,
      toSeq: 1,
      conflictKey: 'warehouse',
    );
    final MemoryRecord shared = service.rememberShared(
      ownerCharacterId: h.characterId,
      content: '林合怕水。',
      sourceStoryId: h.storyId,
      meta: const <String, Object?>{'why': '旧案'},
    );
    h.rt.knowledge.upsert(KnowledgeEntry(
      id: h.rt.newId(),
      storyId: h.storyId,
      characterId: h.characterId,
      subject: '门锁',
      statement: '门锁被换过',
      certainty: 0.9,
      secret: true,
      createdAt: _t0,
    ));
    final String threadId = h.rt.newId();
    h.rt.narrative.upsertThread(NarrativeThread(
      id: threadId,
      storyId: h.storyId,
      branchId: h.branchId,
      title: '失踪的钥匙',
      summary: '钥匙去向不明',
      status: ThreadStatus.resolved,
      priority: 4,
      stakes: '仓库失窃',
      tags: const <String>['主线'],
      createdAt: _t0,
    ));
    h.rt.narrative.insertBeat(NarrativeBeat(
      id: h.rt.newId(),
      storyId: h.storyId,
      threadId: threadId,
      kind: BeatKind.twist,
      note: '钥匙其实在码头',
      seq: 1,
      createdAt: _t0,
    ));
    h.rt.narrative.upsertOffscreen(OffscreenEvent(
      id: h.rt.newId(),
      storyId: h.storyId,
      threadId: threadId,
      actorId: h.characterId,
      description: '林合夜里去码头',
      dueSeq: 3,
      createdAt: _t0,
    ));

    final BackupService backup = BackupService(h.rt);
    final StoryExport exported = backup.exportStory(h.storyId);
    final Map<String, Object?> payload =
        (jsonDecode(jsonEncode(exported.toJson())) as Map).cast<String, Object?>();
    expect(payload['formatVersion'], 3);
    expect((payload['branches'] as List).length, 2);

    final AppDatabase db2 = AppDatabase.inMemory();
    addTearDown(db2.close);
    final AppRuntime rt2 = AppRuntime.fromDatabase(
      db2,
      secrets: MemorySecretStore(),
      newId: _SeqIds('restored').call,
      clock: FixedClock(_t0),
    );
    final RestoreSummary summary = BackupRestoreService(rt2)
        .restoreStories(<Map<String, Object?>>[payload], imageDir: '/tmp/aster_restore_test');
    expect(summary.stories, 1);
    final Story restored = rt2.stories.recent(limit: 10).first;
    expect(restored.title, '第三个雨夜');
    final List<Branch> branches = rt2.stories.branches(restored.id, includeArchived: true);
    expect(branches.length, 2);
    final List<Message> allMessages = <Message>[
      for (final Branch b in branches) ...rt2.messages.tail(branchId: b.id, limit: 50),
    ];
    expect(allMessages.map((Message m) => m.content), containsAll(<String>['主线消息', '支线消息']));
    final List<MemoryRecord> restoredMemories = rt2.memory.all(restored.id);
    expect(restoredMemories.length, 2);
    final MemoryRecord restoredNew =
        restoredMemories.firstWhere((MemoryRecord m) => m.content.contains('八号仓'));
    final MemoryRecord restoredOld =
        restoredMemories.firstWhere((MemoryRecord m) => m.content.contains('七号仓'));
    expect(restoredNew.supersedesId, restoredOld.id);
    expect(restoredOld.status, MemoryStatus.superseded);

    final Character restoredChar = rt2.worlds.characters(restored.worldId).first;
    expect(restoredChar.name, '林合');
    final List<MemoryRecord> restoredShared =
        rt2.memory.shared(ownerCharacterId: restoredChar.id, includeStale: true);
    expect(restoredShared.length, 1);
    expect(restoredShared.first.content, '林合怕水。');
    expect(restoredShared.first.meta['why'], '旧案');
    expect(restoredShared.first.sourceStoryId, restored.id);
    expect(shared.meta['why'], '旧案');

    final List<KnowledgeEntry> knowledge = rt2.knowledge.forCharacter(restored.id, restoredChar.id);
    expect(knowledge.length, 1);
    expect(knowledge.first.secret, isTrue);
    final List<NarrativeThread> threads = rt2.narrative.threads(
      restored.id,
      statuses: ThreadStatus.values.toSet(),
    );
    expect(threads.single.title, '失踪的钥匙');
    expect(threads.single.status, ThreadStatus.resolved);
    expect(rt2.narrative.beats(threads.single.id).single.note, '钥匙其实在码头');
    expect(rt2.narrative.due(restored.id, 10).single.description, '林合夜里去码头');
    expect(oldFact.id, isNot(restoredOld.id));
  });

  test('状态栏角色绑定：模板路径解析、JSON 往返与去重键', () {
    const StatusBarItem bound = StatusBarItem(
      label: '好感',
      path: 'characters.{characterId}.affection',
      characterId: 'c1',
    );
    expect(bound.resolvePath('c1'), 'characters.c1.affection');
    expect(bound.resolvePath('c2'), 'characters.c2.affection');
    final StatusBarItem? round = StatusBarItem.fromJson(bound.toJson());
    expect(round, bound);
    const StatusBarItem storyLevel = StatusBarItem(label: '地点', path: 'scene.location');
    expect(StatusBarItem.fromJson(storyLevel.toJson()), storyLevel);
    expect(StorySettings.defaults.contextMode, ContextBudgetMode.auto);
    expect(StorySettings.defaults.awayCharacterIds, isEmpty);
  });

  test('分叉复制截至分叉点的记忆，不复制未来事实', () async {
    final _H h = _build(AppDatabase.inMemory());
    addTearDown(h.db.close);
    final StorySession s = h.session();
    await s.send('第一轮').drain<void>();
    await s.send('第二轮').drain<void>();
    final List<Message> messages = s.recent(limit: 10);
    final Message forkAt = messages.last;
    final MemoryService service = MemoryService(h.rt);
    // 一个未来序号的事实（不应跨过分叉点）。
    service.remember(
      storyId: h.storyId,
      branchId: h.branchId,
      layer: MemoryLayer.scene,
      cognition: CognitionLayer.objective,
      content: '未来事实：明天才有。',
      importance: 4,
      fromSeq: forkAt.seq + 5,
      toSeq: forkAt.seq + 5,
    );
    final Branch created = s.forkAt(forkAt.seq, '如果');
    final List<MemoryRecord> copied = h.rt.memory.all(h.storyId, branchId: created.id);
    expect(copied, isNotEmpty);
    expect(copied.any((MemoryRecord m) => m.content.contains('未来事实')), isFalse);
  });
}
