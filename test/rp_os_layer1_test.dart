// RP-OS 第一层：记忆时序/来源/实体召回、身份解析、AI 剧情角色收录。
import 'dart:convert';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/context/character_state.dart';
import 'package:aster_rp/core/context/context_compiler.dart';
import 'package:aster_rp/core/domain/cast_proposal.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/narrative_segments.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/memory_dao.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/backup_restore_service.dart';
import 'package:aster_rp/core/services/backup_service.dart';
import 'package:aster_rp/core/services/memory_service.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';

class _Ids {
  int _n = 0;
  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

final DateTime _t0 = DateTime.utc(2026, 12, 1, 9);

class _Adapter implements TextAdapter {
  _Adapter({this.streamText = '雨夜的码头很安静。'});

  String streamText;
  String completeText = '';
  int streamCalls = 0;
  int completeCalls = 0;
  final List<GenerationRequest> streamRequests = <GenerationRequest>[];
  final List<GenerationRequest> completeRequests = <GenerationRequest>[];

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    streamCalls += 1;
    streamRequests.add(request);
    yield GenerationChunk(delta: streamText);
    yield const GenerationChunk(
      done: true,
      finishReason: 'stop',
      usage: TokenUsage(promptTokens: 120, completionTokens: 30),
    );
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    completeCalls += 1;
    completeRequests.add(request);
    return GenerationResult(
      text: completeText,
      usage: const TokenUsage(promptTokens: 120, completionTokens: 30),
      finishReason: 'stop',
      model: request.model,
    );
  }

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {}
}

class _H {
  _H(this.db, this.rt, this.adapter, this.worldId, this.storyId, this.branchId, this.characterId,
      this.providerId);

  final AppDatabase db;
  final AppRuntime rt;
  final _Adapter adapter;
  final String worldId;
  final String storyId;
  final String branchId;
  final String characterId;
  final String providerId;

  StorySession session() => StorySession(rt, story: rt.stories.byId(storyId)!)..load();
}

_H _build(
  AppDatabase db, {
  _Adapter? adapter,
  StorySettings settings = const StorySettings(),
  String? utilityProviderId,
}) {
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
  final String characterId = rt.newId();
  rt.worlds.upsertCharacter(Character(
    id: characterId,
    worldId: worldId,
    name: '林合',
    role: '警探',
    aliases: const <String>['阿合', 'ahe'],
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
      'characters': <String, Object?>{
        '林合': <String, Object?>{'mood': '警惕'},
        'ahe': <String, Object?>{'mood': '警惕'},
      },
    }),
    createdAt: _t0,
  );
  final String providerId = rt.newId();
  rt.providers.upsert(
    ProviderProfile(
      id: providerId,
      name: 'fake-main',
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
  String? utilityId = utilityProviderId;
  if (utilityId != null) {
    rt.providers.upsert(
      ProviderProfile(
        id: utilityId,
        name: 'fake-utility',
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
  }
  rt.stories.updateSettings(
    storyId,
    settings.copyWith(
      providerId: providerId,
      modelId: 'fake-1',
      useUtilityModel: utilityId != null,
      utilityProviderId: utilityId,
      utilityModelId: utilityId == null ? null : 'util-model',
      summarizeEveryTurns: 0,
    ),
  );
  for (final DataCategory c in <DataCategory>[DataCategory.chat, DataCategory.memory]) {
    rt.auth.setGrant(storyId: storyId, providerId: providerId, category: c, allowed: true, at: _t0);
    if (utilityId != null) {
      rt.auth.setGrant(storyId: storyId, providerId: utilityId, category: c, allowed: true, at: _t0);
    }
  }
  return _H(db, rt, a, worldId, storyId, branchId, characterId, providerId);
}

const String _castBlock = '''
新来的船工周沉推开了门，他把湿透的斗笠放在桌上。

```cast
{"create":[{"name":"周沉","role":"船工","persona":"沉默寡言，手上总有旧伤","appearance":"高瘦","speechStyle":"话少","background":"码头新来的帮工","goals":["查明旧案"],"aliases":["老周"],"importance":2,"reason":"可能成为长期配角","evidence":"新来的船工周沉推开了门"}]}
```''';

void main() {
  group('记忆时序、实体与冲突', () {
    test('meta 往返与 getter：memoryType/entities/relations/validity/confidence/evidence', () {
      final MemoryRecord r = MemoryRecord(
        id: 'm1',
        layer: MemoryLayer.arc,
        content: '林合怕水',
        createdAt: _t0,
        fromSeq: 1,
        toSeq: 2,
        meta: const <String, Object?>{
          'memoryType': 'semantic',
          'entities': <String>['林合', '阿合'],
          'relations': <Object?>[
            <String, Object?>{'subject': '林合', 'predicate': '害怕', 'object': '水', 'confidence': 0.8},
          ],
          'validFromSeq': 1,
          'validToSeq': 5,
          'confidence': 0.9,
          'evidence': <String>['他不敢靠近水'],
          'consolidatedFrom': <String>['m0'],
        },
      );
      expect(r.memoryType, 'semantic');
      expect(r.metaEntities, <String>['林合', '阿合']);
      expect(r.metaRelations.single['predicate'], '害怕');
      expect(r.validFromSeq, 1);
      expect(r.validToSeq, 5);
      expect(r.isValidAt(3), isTrue);
      expect(r.isValidAt(6), isFalse);
      expect(r.confidence, 0.9);
      expect(r.evidence, <String>['他不敢靠近水']);
      expect(r.consolidatedFrom, <String>['m0']);
    });

    test('时序有效性：过期/未来事实不污染当前召回，旧版本可追溯', () {
      final _H h = _build(AppDatabase.inMemory());
      addTearDown(h.db.close);
      final MemoryService service = MemoryService(h.rt);
      final MemoryRecord oldFact = service.remember(
        storyId: h.storyId,
        branchId: h.branchId,
        layer: MemoryLayer.arc,
        cognition: CognitionLayer.objective,
        content: '仓库钥匙在林合手里',
        importance: 4,
        fromSeq: 1,
        toSeq: 3,
        meta: const <String, Object?>{'validFromSeq': 1, 'validToSeq': 5, 'confidence': 0.9},
      );
      final MemoryRecord newFact = service.remember(
        storyId: h.storyId,
        branchId: h.branchId,
        layer: MemoryLayer.arc,
        cognition: CognitionLayer.objective,
        content: '仓库钥匙已经被周沉拿走',
        importance: 4,
        fromSeq: 6,
        toSeq: 9,
        meta: const <String, Object?>{'validFromSeq': 6, 'confidence': 0.9},
      );
      final RecallResult early = h.rt.memory.recallForTurn(
        storyId: h.storyId,
        currentSeq: 3,
        branchId: h.branchId,
        queryText: '仓库钥匙',
        entities: const <String>['林合'],
      );
      expect(early.selected.map((MemoryRecord m) => m.id), <String>[oldFact.id]);
      expect(
        early.diagnostics.any((RecallDiagnostic d) =>
            d.record.id == newFact.id && !d.selected && d.reason == 'future_seq'),
        isTrue,
      );

      final RecallResult late = h.rt.memory.recallForTurn(
        storyId: h.storyId,
        currentSeq: 9,
        branchId: h.branchId,
        queryText: '仓库钥匙',
        entities: const <String>['林合'],
      );
      expect(late.selected.map((MemoryRecord m) => m.id), <String>[newFact.id]);
      expect(
        late.diagnostics.any((RecallDiagnostic d) =>
            d.record.id == oldFact.id && !d.selected && d.reason == 'expired'),
        isTrue,
      );
      // Old row still traceable, just not recalled as current truth.
      expect(h.rt.memory.byId(oldFact.id), isNotNull);
    });

    test('实体命中加权与别名召回：meta.entities 命中优于普通文本', () {
      final _H h = _build(AppDatabase.inMemory());
      addTearDown(h.db.close);
      final MemoryService service = MemoryService(h.rt);
      final MemoryRecord withEntity = service.remember(
        storyId: h.storyId,
        branchId: h.branchId,
        layer: MemoryLayer.arc,
        cognition: CognitionLayer.objective,
        content: '甲事实',
        importance: 4,
        fromSeq: 1,
        toSeq: 2,
        meta: <String, Object?>{'entities': <String>[h.characterId, '阿合']},
      );
      final MemoryRecord withoutEntity = service.remember(
        storyId: h.storyId,
        branchId: h.branchId,
        layer: MemoryLayer.arc,
        cognition: CognitionLayer.objective,
        content: '乙事实',
        importance: 4,
        fromSeq: 1,
        toSeq: 2,
      );
      final RecallResult res = h.rt.memory.recallForTurn(
        storyId: h.storyId,
        currentSeq: 3,
        branchId: h.branchId,
        entities: const <String>['阿合'],
      );
      expect(res.selected.first.id, withEntity.id,
          reason: '别名查询命中 meta.entities 时应加权召回同一实体记忆');
      final double entityScore =
          res.diagnostics.firstWhere((RecallDiagnostic d) => d.record.id == withEntity.id).score;
      final double plainScore =
          res.diagnostics.firstWhere((RecallDiagnostic d) => d.record.id == withoutEntity.id).score;
      expect(entityScore, greaterThan(plainScore));
    });

    test('知识隔离：角色认知记忆只对当前角色返回，离场/他人私有记忆不泄漏', () {
      final _H h = _build(AppDatabase.inMemory());
      addTearDown(h.db.close);
      final MemoryService service = MemoryService(h.rt);
      final MemoryRecord objective = service.remember(
        storyId: h.storyId,
        branchId: h.branchId,
        layer: MemoryLayer.scene,
        cognition: CognitionLayer.objective,
        content: '码头起雾了',
        fromSeq: 1,
        toSeq: 2,
      );
      final MemoryRecord own = service.remember(
        storyId: h.storyId,
        branchId: h.branchId,
        layer: MemoryLayer.scene,
        cognition: CognitionLayer.character,
        characterId: h.characterId,
        content: '林合知道密道入口',
        fromSeq: 1,
        toSeq: 2,
      );
      final MemoryRecord other = service.remember(
        storyId: h.storyId,
        branchId: h.branchId,
        layer: MemoryLayer.scene,
        cognition: CognitionLayer.character,
        characterId: 'other-char',
        content: '别人知道秘密',
        fromSeq: 1,
        toSeq: 2,
      );
      final List<MemoryRecord> forLinhe = h.rt.memory.recallForTurn(
        storyId: h.storyId,
        currentSeq: 3,
        branchId: h.branchId,
        cognition: CognitionLayer.character,
        characterId: h.characterId,
        limit: 20,
      ).selected;
      final Set<String> ids = forLinhe.map((MemoryRecord m) => m.id).toSet();
      expect(ids, containsAll(<String>[objective.id, own.id]));
      expect(ids, isNot(contains(other.id)));
      final List<MemoryRecord> forOther = h.rt.memory.recallForTurn(
        storyId: h.storyId,
        currentSeq: 3,
        branchId: h.branchId,
        cognition: CognitionLayer.character,
        characterId: 'other-char',
        limit: 20,
      ).selected;
      expect(forOther.map((MemoryRecord m) => m.id), isNot(contains(own.id)));
    });

    test('滚动摘要生成确定性反思记录（关系/状态变化），重复滚动不重复写入', () async {
      final _H h = _build(AppDatabase.inMemory());
      addTearDown(h.db.close);
      h.adapter.completeText = '''
```memory
{
  "summary": "林合把钥匙交给玩家，并约定明晚一起去仓库。",
  "events": [],
  "facts": [],
  "promises": [{"who": "林合", "to": "玩家", "what": "明晚一起去仓库", "status": "fulfilled"}],
  "foreshadowing": [],
  "relationships": [{"a": "林合", "b": "玩家", "change": "开始合作", "evidence": "交出钥匙"}],
  "knowledge": [],
  "openQuestions": [],
  "quotes": []
}
```''';
      final MemoryService service = MemoryService(h.rt);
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
      final StorySession session = h.session();
      await service.maybeRoll(session: session, uptoSeq: 8, forceEveryTurns: 4);
      List<MemoryRecord> reflections = h.rt.memory
          .all(h.storyId, layer: MemoryLayer.arc, includeStale: false)
          .where((MemoryRecord m) => m.tags.contains('reflection'))
          .toList();
      expect(reflections.length, 1);
      final MemoryRecord reflection = reflections.single;
      expect(reflection.content, contains('关系/状态变化'));
      expect(reflection.content, contains('林合'));
      expect(reflection.content, contains('开始合作'));
      expect(reflection.meta['memoryType'], 'relationship');
      expect(reflection.meta['reflection'], isTrue);
      expect(reflection.metaEntities, contains('林合'));
      expect(reflection.metaRelations, isNotEmpty);

      await service.maybeRoll(session: session, uptoSeq: 8, forceEveryTurns: 4);
      reflections = h.rt.memory
          .all(h.storyId, layer: MemoryLayer.arc, includeStale: false)
          .where((MemoryRecord m) => m.tags.contains('reflection'))
          .toList();
      expect(reflections.length, 1, reason: '重复滚动不得重复生成同一条反思记录');
    });

    test('冲突 supersede 与幂等：同 conflictKey 新事实替代旧事实，重复写入不产生重复行', () {
      final _H h = _build(AppDatabase.inMemory());
      addTearDown(h.db.close);
      final MemoryService service = MemoryService(h.rt);
      final MemoryRecord first = service.rememberFact(
        storyId: h.storyId,
        branchId: h.branchId,
        content: '七号仓的钥匙在林合手里',
        conflictKey: 'warehouse.key',
        fromSeq: 1,
        toSeq: 1,
      );
      final MemoryRecord duplicate = service.rememberFact(
        storyId: h.storyId,
        branchId: h.branchId,
        content: '七号仓的钥匙在林合手里',
        conflictKey: 'warehouse.key',
        fromSeq: 1,
        toSeq: 1,
      );
      expect(duplicate.id, first.id, reason: '重复提交必须幂等');
      expect(h.rt.memory.all(h.storyId).length, 1);

      final MemoryRecord second = service.rememberFact(
        storyId: h.storyId,
        branchId: h.branchId,
        content: '七号仓的钥匙被周沉拿走',
        conflictKey: 'warehouse.key',
        fromSeq: 2,
        toSeq: 2,
      );
      expect(second.supersedesId, first.id);
      final MemoryRecord oldAfter = h.rt.memory.byId(first.id)!;
      expect(oldAfter.status, MemoryStatus.superseded);
      final RecallResult recall = h.rt.memory.recallForTurn(
        storyId: h.storyId,
        currentSeq: 3,
        branchId: h.branchId,
        queryText: '钥匙',
      );
      expect(recall.selected.map((MemoryRecord m) => m.id), <String>[second.id]);
      expect(recall.selected.map((MemoryRecord m) => m.id), isNot(contains(first.id)));
    });
  });

  group('CharacterStateResolver 身份解析', () {
    const Character linhe = Character(
      id: 'c1',
      worldId: 'w1',
      name: '林合',
      aliases: <String>['阿合'],
    );

    test('候选顺序 id -> name -> alias；非法名字路径被跳过；只读现有前缀', () {
      const Character linheValid = Character(
        id: 'c1',
        worldId: 'w1',
        name: 'Linhe',
        aliases: <String>['ahe', '林合'],
      );
      expect(CharacterStateResolver.candidatePrefixes(linheValid),
          <String>['characters.c1', 'characters.Linhe', 'characters.ahe']);
      expect(CharacterStateResolver.candidatePrefixes(linhe),
          <String>['characters.c1'],
          reason: '中文名字/别名不满足 validatePath 的 ASCII 段规则，必须跳过');

      final StoryState state = StoryState(<String, Object?>{
        'characters': <String, Object?>{
          'Linhe': <String, Object?>{'mood': '警惕'},
          'ahe': <String, Object?>{'trust': 3},
        },
      });
      expect(CharacterStateResolver.findPrefix(state, linheValid), 'characters.Linhe');
      expect(CharacterStateResolver.resolveFieldPath(state, linheValid, 'mood'),
          'characters.Linhe.mood');
      expect(CharacterStateResolver.resolveFieldPath(state, linheValid, 'affection'),
          'characters.c1.affection',
          reason: '新字段写规范 ID 路径');
      expect(
          CharacterStateResolver.resolveTemplatePath(
              state, 'characters.{characterId}.mood', linheValid),
          'characters.Linhe.mood');
      expect(
          CharacterStateResolver.canonicalizePath(
              state, 'characters.ahe.mood', <Character>[linheValid]),
          'characters.Linhe.mood');
    });

    test('状态栏用户改值：已有旧路径优先保留，新路径写规范 ID；快照真实路径不改写', () {
      final _H h = _build(AppDatabase.inMemory());
      addTearDown(h.db.close);
      final StorySession session = h.session();
      session.setUserStateValue('characters.ahe.mood', '冷静');
      expect(session.state.readString('characters.ahe.mood'), '冷静');
      session.setUserStateValue('characters.ahe.trust', 5);
      expect(session.state.read('characters.${h.characterId}.trust'), 5);
    });

    test('编译器动态角色状态复用同一解析器（含别名路径）', () {
      final _H h = _build(AppDatabase.inMemory());
      addTearDown(h.db.close);
      final Story story = h.rt.stories.byId(h.storyId)!;
      final World world = h.rt.worlds.byId(h.worldId)!;
      final List<Character> cast = h.rt.worlds.characters(h.worldId);
      final CompiledPrompt prompt = const ContextCompiler().compile(CompileRequest(
        story: story,
        world: world,
        characters: cast,
        persona: h.rt.worlds.personas(h.worldId).first,
        state: StoryState(<String, Object?>{
          'characters': <String, Object?>{
            'ahe': <String, Object?>{'mood': '冷'},
          },
        }),
        transcript: const <Message>[],
        playerInput: '你看着他。',
        activeSpeaker: cast.firstWhere((Character c) => c.id == h.characterId),
      ));
      expect(prompt.messages.first.content, contains('characters.ahe.mood'));
    });
  });

  group('CastProposalParser 与校验器', () {
    test('容错解析：尾逗号/单引号/缺尾围栏，坏 JSON 返回空', () {
      final List<CastProposalDraft> ok = CastProposalParser.parse(
        "{'create': [{'name': '周沉', 'evidence': '周沉推开门',},],}",
      );
      expect(ok.single.name, '周沉');
      expect(CastProposalParser.parse('```cast\n{"create":[{"name":"甲","evidence":"甲出现"}]}').single.name,
          '甲');
      expect(CastProposalParser.parse('{broken'), isEmpty);
      expect(CastProposalParser.parse(null), isEmpty);
    });

    test('确定性校验：重名/别名/证据/控制字符/上限/字段清洗', () {
      final Character existing = const Character(
        id: 'c1',
        worldId: 'w1',
        name: '林合',
        aliases: <String>['老林'],
      );
      final String prose = '新来的船工周沉推开了门，他把斗笠放在桌上。';
      final CastValidationResult res = CastProposalValidator.validate(
        <CastProposalDraft>[
          const CastProposalDraft(name: '老林', evidence: '新来的船工周沉'),
          const CastProposalDraft(name: '周沉', evidence: '新来的船工周沉推开了门', importance: 9,
              aliases: <String>['周沉', '老周']),
          const CastProposalDraft(name: '周沉', evidence: '新来的船工周沉推开了门'),
          const CastProposalDraft(name: '编造者', evidence: '正文里根本没有这句话'),
          const CastProposalDraft(name: '坏\n名字', evidence: '新来的船工周沉'),
          const CastProposalDraft(name: '第三人', evidence: '新来的船工周沉'),
          const CastProposalDraft(name: '第四人', evidence: '新来的船工周沉'),
        ],
        cast: <Character>[existing],
        prose: prose,
        personaName: '沈默',
        narratorName: '旁白',
      );
      expect(res.accepted.length, 2);
      expect(res.accepted.first.name, '周沉');
      expect(res.accepted.first.importance, 5, reason: 'importance clamp 1..5');
      expect(res.accepted.first.aliases, <String>['老周'], reason: 'aliases 不含 name');
      final List<String> codes = res.rejected.map((CastProposalRejection r) => r.code).toList();
      expect(codes, containsAll(<String>[
        'duplicate_character',
        'duplicate_character',
        'evidence_mismatch',
        'invalid_name',
        'over_limit',
      ]));
    });
  });

  group('AI 剧情角色收录生命周期', () {
    test('ask：校验后写 pending，不创建角色；接受后成为正式 Character 并保留来源', () async {
      final _H h = _build(AppDatabase.inMemory(), adapter: _Adapter(streamText: _castBlock));
      addTearDown(h.db.close);
      final StorySession session = h.session();
      final List<TurnEvent> events = await session.send('我推开门。').toList();
      expect(events.last, isA<TurnCommitted>());
      expect(session.cast.length, 1, reason: 'ask 模式下未确认前不创建角色');
      final List<CastProposal> pending = session.pendingCastProposals();
      expect(pending.length, 1);
      expect(pending.single.draft.name, '周沉');
      // 正文不泄漏 cast 块
      final Message reply = session.recent(limit: 4).firstWhere((Message m) => !m.isPlayer);
      expect(reply.content, isNot(contains('```cast')));
      expect(reply.content, contains('周沉推开了门'));

      final Character created = session.acceptCastProposal(pending.single.id);
      expect(created.name, '周沉');
      expect(session.cast.map((Character c) => c.name), contains('周沉'));
      final Map<String, Object?> intake =
          (created.extra['aiIntake']! as Map).cast<String, Object?>();
      expect(intake['evidence'], contains('周沉'));
      expect(intake['sourceTurnId'], isNotNull);
      expect(session.pendingCastProposals(), isEmpty);
    });

    test('off：不请求契约、忽略块且仍清洗正文', () async {
      final _H h = _build(
        AppDatabase.inMemory(),
        adapter: _Adapter(streamText: _castBlock),
        settings: const StorySettings(characterIntakeMode: CharacterIntakeMode.off),
      );
      addTearDown(h.db.close);
      final StorySession session = h.session();
      final CompiledPrompt preview = session.preview('我推开门。');
      expect(preview.messages.first.content, isNot(contains('```cast')));
      await session.send('我推开门。').drain<void>();
      expect(session.pendingCastProposals(), isEmpty);
      expect(session.cast.length, 1);
      final Message reply = session.recent(limit: 4).firstWhere((Message m) => !m.isPlayer);
      expect(reply.content, isNot(contains('```cast')));
    });

    test('auto：合法提议自动创建，非法提议不创建且不失败回合', () async {
      final _H h = _build(
        AppDatabase.inMemory(),
        adapter: _Adapter(streamText: _castBlock),
        settings: const StorySettings(characterIntakeMode: CharacterIntakeMode.auto),
      );
      addTearDown(h.db.close);
      final StorySession session = h.session();
      final List<TurnEvent> events = await session.send('我推开门。').toList();
      expect(events.last, isA<TurnCommitted>());
      expect(session.cast.map((Character c) => c.name), contains('周沉'));
      expect(session.pendingCastProposals(), isEmpty);
      final Character added = session.cast.firstWhere((Character c) => c.name == '周沉');
      expect((added.extra['aiIntake']! as Map)['auto'], isTrue);

      // 非法证据：回合仍提交，但不创建角色
      final _H bad = _build(
        AppDatabase.inMemory(),
        adapter: _Adapter(
          streamText: '完全无关的正文。\n```cast\n{"create":[{"name":"假人","evidence":"正文里没有"}]}\n```',
        ),
        settings: const StorySettings(characterIntakeMode: CharacterIntakeMode.auto),
      );
      addTearDown(bad.db.close);
      final StorySession badSession = bad.session();
      final List<TurnEvent> badEvents = await badSession.send('我推开门。').toList();
      expect(badEvents.last, isA<TurnCommitted>());
      expect(badSession.cast.length, 1);
      expect(badSession.pendingCastProposals(), isEmpty);
    });

    test('confirm 模式：角色提议随正文 messagesOnly 持久化，不等 confirmPatch', () async {
      final _H h = _build(
        AppDatabase.inMemory(),
        adapter: _Adapter(
          streamText: '新来的船工周沉推开了门。\n'
              '```state\n{"ops":[{"kind":"set","path":"scene.weather","value":"雨","reason":"下雨","evidence":"雨"}]}\n```\n'
              '```cast\n{"create":[{"name":"周沉","evidence":"新来的船工周沉推开了门"}]}\n```',
        ),
        settings: const StorySettings(stateWriteMode: StateWriteMode.confirm),
      );
      addTearDown(h.db.close);
      final StorySession session = h.session();
      final List<TurnEvent> events = await session.send('我推开门。').toList();
      final TurnAwaitingConfirmation awaiting =
          events.whereType<TurnAwaitingConfirmation>().single;
      expect(session.pendingCastProposals().length, 1,
          reason: '正文已提交时角色提议必须已经持久化');
      expect(session.state.read('scene.weather'), isNull, reason: '状态补丁仍在等待确认');
      await session.confirmPatch(awaiting.turn);
      expect(session.state.readString('scene.weather'), '雨');
      expect(session.pendingCastProposals().length, 1);
    });

    test('utility 单次提取同时输出 state + cast，不新增请求，主模型不要求 cast', () async {
      final AppDatabase db = AppDatabase.inMemory();
      final _H h = _build(db, adapter: _Adapter());
      addTearDown(db.close);
      // 增加第二个副模型并打开开关
      final String utilityId = h.rt.newId();
      h.rt.providers.upsert(
        ProviderProfile(
          id: utilityId,
          name: 'fake-utility',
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
          characterIntakeMode: CharacterIntakeMode.ask,
        ),
      );
      h.rt.auth.setGrant(
        storyId: h.storyId,
        providerId: utilityId,
        category: DataCategory.chat,
        allowed: true,
        at: _t0,
      );
      h.adapter.streamText = '雨夜里，新来的船工周沉推开了门。';
      h.adapter.completeText = '```state\n'
          '{"ops":[{"kind":"set","path":"scene.weather","value":"雨","reason":"下雨","evidence":"雨夜"}]}\n'
          '```\n'
          '```cast\n{"create":[{"name":"周沉","evidence":"新来的船工周沉推开了门"}]}\n```';
      final StorySession session = h.session();
      final CompiledPrompt preview = session.preview('我推开门。');
      expect(preview.messages.first.content, isNot(contains('```cast')),
          reason: 'utility 模式下主模型不输出 cast 契约');
      final List<TurnEvent> events = await session.send('我推开门。').toList();
      expect(events.last, isA<TurnCommitted>());
      expect(h.adapter.streamCalls, 1);
      expect(h.adapter.completeCalls, 1, reason: 'state + cast 复用同一次副模型调用');
      expect(session.state.readString('scene.weather'), '雨');
      expect(session.pendingCastProposals().single.draft.name, '周沉');
      final List<Map<String, Object?>> audits = db.query(
        'SELECT * FROM outbound_audit WHERE story_id = ? ORDER BY created_at ASC',
        <Object?>[h.storyId],
      );
      expect(audits.any((Map<String, Object?> a) => a['model'] == 'util-model'), isTrue);
    });

    test('撤销清理 pending 提议；自动收录的角色在无引用时删除', () async {
      final _H h = _build(AppDatabase.inMemory(), adapter: _Adapter(streamText: _castBlock));
      addTearDown(h.db.close);
      final StorySession session = h.session();
      await session.send('我推开门。').drain<void>();
      expect(session.pendingCastProposals().length, 1);
      session.undoLastMessage();
      expect(session.pendingCastProposals(), isEmpty);
      expect(
        h.rt.castProposals.allForStory(h.storyId).single.status,
        CastProposalStatus.dismissed,
      );

      final _H auto = _build(
        AppDatabase.inMemory(),
        adapter: _Adapter(streamText: _castBlock),
        settings: const StorySettings(characterIntakeMode: CharacterIntakeMode.auto),
      );
      addTearDown(auto.db.close);
      final StorySession autoSession = auto.session();
      await autoSession.send('我推开门。').drain<void>();
      expect(autoSession.cast.length, 2);
      autoSession.undoLastMessage();
      expect(autoSession.cast.length, 1, reason: '撤销回合后自动创建且无引用的角色应被清理');
    });

    test('编辑/swipe 改写正文后证据失效的 pending 提议自动 dismissed', () async {
      final _H h = _build(AppDatabase.inMemory(), adapter: _Adapter(streamText: _castBlock));
      addTearDown(h.db.close);
      final StorySession session = h.session();
      await session.send('我推开门。').drain<void>();
      final Message reply = session.recent(limit: 4).firstWhere((Message m) => !m.isPlayer);
      session.editMessage(reply.id, '完全改写过的正文，没有那个新船工。');
      expect(session.pendingCastProposals(), isEmpty);
      expect(h.rt.castProposals.allForStory(h.storyId).single.status,
          CastProposalStatus.dismissed);

      final _H h2 = _build(AppDatabase.inMemory(), adapter: _Adapter(streamText: _castBlock));
      addTearDown(h2.db.close);
      final StorySession s2 = h2.session();
      await s2.send('我推开门。').drain<void>();
      final Message reply2 = s2.recent(limit: 4).firstWhere((Message m) => !m.isPlayer);
      s2.updateActiveSwipe(
        messageId: reply2.id,
        content: '另一版正文。',
        segments: const <NarrativeSegment>[],
      );
      expect(s2.pendingCastProposals(), isEmpty);
    });

    test('备份/恢复保留角色提议与 AI 来源；旧备份缺字段仍可恢复', () async {
      final _H h = _build(AppDatabase.inMemory(), adapter: _Adapter(streamText: _castBlock));
      addTearDown(h.db.close);
      final StorySession session = h.session();
      await session.send('我推开门。').drain<void>();
      final CastProposal p = session.pendingCastProposals().single;
      final StoryExport export = BackupService(h.rt).exportStory(h.storyId);
      final Map<String, Object?> payload =
          (jsonDecode(jsonEncode(export.toJson())) as Map).cast<String, Object?>();
      expect((payload['castProposals'] as List).length, 1);

      final AppDatabase db2 = AppDatabase.inMemory();
      addTearDown(db2.close);
      final AppRuntime rt2 = AppRuntime.fromDatabase(
        db2,
        clock: FixedClock(_t0),
        secrets: MemorySecretStore(),
        newId: _Ids().call,
      );
      BackupRestoreService(rt2).restoreStories(
        <Map<String, Object?>>[payload],
        imageDir: '/tmp/aster_l1_restore',
      );
      final Story restored = rt2.stories.recent(limit: 10).single;
      final List<CastProposal> restoredProposals =
          rt2.castProposals.allForStory(restored.id);
      expect(restoredProposals.length, 1);
      expect(restoredProposals.single.draft.name, p.draft.name);
      expect(restoredProposals.single.draft.evidence, p.draft.evidence);

      // Old backup without castProposals restores fine.
      final Map<String, Object?> legacy = Map<String, Object?>.of(payload)..remove('castProposals');
      final AppDatabase db3 = AppDatabase.inMemory();
      addTearDown(db3.close);
      final AppRuntime rt3 = AppRuntime.fromDatabase(
        db3,
        clock: FixedClock(_t0),
        secrets: MemorySecretStore(),
        newId: _Ids().call,
      );
      BackupRestoreService(rt3).restoreStories(
        <Map<String, Object?>>[legacy],
        imageDir: '/tmp/aster_l1_restore_old',
      );
      expect(rt3.stories.recent(limit: 10).length, 1);
    });
  });
}
