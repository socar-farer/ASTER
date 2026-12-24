// v11 JSON 备份往返测试：
// - 原文 segments、多 swipe（含各自快照/rawProseAvailable/meta/patch 字段）完整恢复；
// - 非默认 preset 全 v11 字段、regex/lore 新字段、分支变量隔离、progressEvents、bannedPhrases 往返一致；
// - 移除 v11 键的伪 v10 bundle 恢复时补齐默认值且不丢旧数据；
// - 备份 JSON 不包含 API secret。
import 'dart:convert';
import 'dart:io';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/common.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/message_swipe.dart';
import 'package:aster_rp/core/domain/narrative_segments.dart';
import 'package:aster_rp/core/domain/preset.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/backup_restore_service.dart';
import 'package:aster_rp/core/services/backup_service.dart';
import 'package:aster_rp/core/text/regex_pipeline.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

final DateTime _now = DateTime.utc(2026, 12, 20, 10, 30);
const String _secretValue = 'sk-live-SECRET-DO-NOT-EXPORT-9f8e7d6c5b';

class _SeqIds {
  _SeqIds(this.prefix);
  final String prefix;
  int _n = 0;
  String call() => '${prefix}_${(++_n).toString().padLeft(5, '0')}';
}

class _Fixture {
  _Fixture(this.db, this.rt, this.story, this.settings, this.cardJson, this.b1, this.b2);

  final AppDatabase db;
  final AppRuntime rt;
  final Story story;
  final StorySettings settings;
  final Json cardJson;
  final Branch b1;
  final Branch b2;
}

Future<_Fixture> _seed(Directory temp, String label) async {
  final AppDatabase db = AppDatabase.inMemory();
  final MemorySecretStore secrets = MemorySecretStore(<String, String>{
    'sec-ref-1': _secretValue,
  });
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    clock: FixedClock(_now),
    secrets: secrets,
    newId: _SeqIds('${label}_new_').call,
    pluginRoot: p.join(temp.path, '${label}_plugins'),
  );

  db.db.execute(
    'INSERT INTO providers(id, name, kind, base_url, secret_ref, created_at, updated_at) '
    "VALUES('prov-1', '测试', 'openAiCompatible', 'https://example.invalid/v1', 'sec-ref-1', 1, 1)",
  );

  const Json cardJson = <String, Object?>{
    'spec': 'chara_card_v2',
    'system_prompt': '角色卡专属系统提示',
    'extensions': <String, Object?>{'depth': 3},
  };
  rt.worlds.upsert(World(
    id: 'w_$label',
    title: '雾港',
    premise: '雨夜',
    setting: '1927',
    rules: '',
    tone: '冷峻',
    createdAt: _now,
    updatedAt: _now,
  ));
  rt.worlds.upsertPersona(Persona(id: 'per_$label', worldId: 'w_$label', name: '我'));
  rt.worlds.upsertCharacter(Character(
    id: 'c1',
    worldId: 'w_$label',
    name: '林合',
    role: '警探',
    persona: '寡言',
    cardJson: cardJson,
    extra: const <String, Object?>{'legacyExtra': 'keep'},
  ));
  rt.worlds.upsertLore(LoreEntry(
    id: 'lore_$label',
    worldId: 'w_$label',
    title: '雾港规则',
    content: '雨夜别出门',
    keys: const <String>['雨夜'],
    caseSensitive: true,
    matchWholeWords: true,
    insertionOrder: 17,
    useRegex: true,
    injectionRole: 'assistant',
    budgetProtected: true,
    sourceKind: kLoreSourceManual,
  ));

  const StorySettings settings = StorySettings(
    stateWriteMode: StateWriteMode.confirm,
    promptMode: PromptMode.tavernCompat,
    activePresetId: 'preset-story-1',
    autoSwitchNewSwipe: false,
    extraBody: <String, Object?>{'top_k': 40, 'custom_flag': true},
    reasoningEffort: 'high',
    primaryCharacterId: 'c1',
    pinnedSpeakerId: 'c1',
    povCharacterId: 'c1',
    outlineCompliance: 'strict',
    outlineAdvanced: <String, Object?>{
      'autoCompleteLowRisk': true,
      'remindOnOverdue': false,
      'rhythmHintEnabled': true,
      'customSub': 'ok',
    },
    pacingStyle: 'slow-burn',
    bannedPhraseScope: 'story',
    suggestionsMode: 'manual',
    stateCardMappings: <Json>[
      <String, Object?>{'id': 'card-hp', 'label': '生命', 'path': 'hp'},
    ],
    cardSystemPromptMode: 'appendMain',
    authorNoteRole: 'user',
    authorNoteDepth: 2,
    prefillPolicy: 'keepRaw',
  );

  final String storyId = 'story_$label';
  final String b1Id = 'b1_$label';
  final String b2Id = 'b2_$label';
  rt.stories.create(
    Story(
      id: storyId,
      worldId: 'w_$label',
      title: '第三个雨夜 v11',
      personaId: 'per_$label',
      activeBranchId: b1Id,
      settings: settings,
      createdAt: _now,
      updatedAt: _now,
    ),
    Branch(id: b1Id, storyId: storyId, name: '主线', isMain: true, headVersion: 2, createdAt: _now),
  );
  rt.stories.insertBranch(Branch(
    id: b2Id,
    storyId: storyId,
    name: '分歧支线',
    isMain: false,
    headVersion: 1,
    createdAt: _now.add(const Duration(minutes: 1)),
  ));

  final List<NarrativeSegment> rawSegments = const <NarrativeSegment>[
    NarrativeSegment.dialogue('原始未加工台词', speakerId: 'c1', speakerName: '林合', emotion: '冷淡'),
    NarrativeSegment.narration('雨声未停。'),
  ];
  rt.messages.insert(Message(
    id: 'm1_$label',
    storyId: storyId,
    branchId: b1Id,
    seq: 1,
    role: MessageRole.character,
    characterId: 'c1',
    content: '林合：「原始未加工台词」\n雨声未停。',
    segments: rawSegments,
    reasoning: '思考内容A',
    meta: const <String, Object?>{'rawProseAvailable': true, 'origin': 'raw-model'},
    createdAt: _now,
  ));
  rt.messages.insert(Message(
    id: 'm2_$label',
    storyId: storyId,
    branchId: b1Id,
    seq: 2,
    role: MessageRole.character,
    characterId: 'c1',
    content: '当前激活候选1',
    segments: const <NarrativeSegment>[NarrativeSegment.dialogue('当前激活候选1', speakerName: '林合')],
    reasoning: 'r-active',
    meta: const <String, Object?>{'slotMeta': 'active'},
    activeSwipeIndex: 1,
    createdAt: _now,
  ));
  rt.messages.insert(Message(
    id: 'm_b2_$label',
    storyId: storyId,
    branchId: b2Id,
    seq: 1,
    role: MessageRole.narrator,
    content: '支线正文',
    segments: const <NarrativeSegment>[NarrativeSegment.narration('支线正文')],
    createdAt: _now,
  ));

  // 两个内容不同的候选快照，验证恢复后各自独立、不串绑。
  rt.states.insertSnapshot(
    id: 'snap-cand-0-$label',
    storyId: storyId,
    branchId: b1Id,
    version: 0,
    seq: 2,
    state: StoryState(const <String, Object?>{
      'scene': <String, Object?>{'weather': '暴雨', 'tension': 9},
    }, revision: 5),
    reason: 'swipe-candidate',
    createdAt: _now,
  );
  rt.states.insertSnapshot(
    id: 'snap-cand-1-$label',
    storyId: storyId,
    branchId: b1Id,
    version: 0,
    seq: 2,
    state: StoryState(const <String, Object?>{
      'scene': <String, Object?>{'weather': '放晴', 'tension': 2},
    }, revision: 6),
    reason: 'swipe-candidate',
    createdAt: _now,
  );

  rt.swipes.insert(MessageSwipe(
    id: 'sw0_$label',
    messageId: 'm2_$label',
    branchId: b1Id,
    swipeIndex: 0,
    content: '林合：「候选0原文」',
    segments: const <NarrativeSegment>[
      NarrativeSegment.dialogue('候选0原文', speakerName: '林合', speakerId: 'c1')
    ],
    reasoning: 'r0',
    statePatchId: 'sp-0',
    patchId: 'p-0',
    stateSnapshotSeq: 4,
    stateSnapshotId: 'snap-cand-0-$label',
    turnId: 'turn-old-1',
    meta: const <String, Object?>{'rawProseAvailable': true, 'slot': 0},
    createdAt: _now,
  ));
  rt.swipes.insert(MessageSwipe(
    id: 'sw1_$label',
    messageId: 'm2_$label',
    branchId: b1Id,
    swipeIndex: 1,
    content: '林合：「候选1原文」',
    segments: const <NarrativeSegment>[
      NarrativeSegment.dialogue('候选1原文', speakerName: '林合', speakerId: 'c1')
    ],
    reasoning: 'r1',
    statePatchId: 'sp-1',
    stateSnapshotSeq: 5,
    stateSnapshotId: 'snap-cand-1-$label',
    turnId: 'turn-old-2',
    meta: const <String, Object?>{'rawProseAvailable': true, 'slot': 1},
    createdAt: _now,
  ));
  rt.swipes.insert(MessageSwipe(
    id: 'sw2_$label',
    messageId: 'm2_$label',
    branchId: b1Id,
    swipeIndex: 2,
    content: '无快照候选2',
    segments: const <NarrativeSegment>[NarrativeSegment.narration('无快照候选2')],
    meta: const <String, Object?>{'plain': true},
    createdAt: _now,
  ));

  rt.presets.upsert(Preset(
    id: 'preset-story-1',
    storyId: storyId,
    name: '故事专属非默认预设',
    description: '带完整 v11 字段',
    blocks: const <PresetBlock>[
      PresetBlock(identifier: 'main', name: '主提示词', content: '你是林合', role: 'system'),
      PresetBlock(identifier: 'chatHistory', name: '历史', marker: 'chatHistory'),
    ],
    prefill: '好，',
    isDefault: false,
    promptOrder: const <String>['main', 'chatHistory'],
    promptOrderGroups: const <String, Object?>{
      'g1': <String, Object?>{'enabled': true},
    },
    samplingJson: const <String, Object?>{'temperature': 0.66, 'top_p': 0.88},
    rawExtensions: const <String, Object?>{
      'spreset': <String, Object?>{
        'params': <Object?>[1, 2]
      },
    },
    source: 'tavernImport',
    revision: 7,
    createdAt: _now,
    updatedAt: _now,
  ));
  rt.presets.upsert(Preset(
    id: 'preset-global-1',
    name: '全局非默认预设',
    isDefault: false,
    promptOrder: const <String>['main'],
    samplingJson: const <String, Object?>{'temperature': 0.5},
    createdAt: _now,
    updatedAt: _now,
  ));

  rt.regexes.upsert(
      RegexRule(
        id: 'rx-$label',
        storyId: storyId,
        name: '输出正则',
        pattern: 'foo',
        replacement: 'bar',
        stage: RegexStage.output,
        order: 3,
        placement: 'prompt_custom',
        promptOnly: true,
        displayOnly: false,
        minDepth: 2,
        maxDepth: 9,
        runOnEdit: true,
        substituteRegex: 2,
        sourceJson: const <String, Object?>{'scriptName': '来源名'},
      ),
      at: _now);
  rt.regexes.upsert(
      RegexRule(
        id: 'rx-global',
        name: '全局正则',
        pattern: 'a',
        replacement: 'b',
        stage: RegexStage.input,
      ),
      at: _now);

  rt.progress.writeVariables(
      b1Id,
      const <String, Object?>{
        'hp': 80,
        'loc': '码头',
        'tags': <Object?>['wet', 'night'],
      },
      _now);
  rt.progress.writeVariables(
      b2Id,
      const <String, Object?>{
        'hp': 15,
        'loc': '仓库',
      },
      _now);

  rt.progress.recordEvent(
    id: 'pe-1-$label',
    storyId: storyId,
    branchId: b1Id,
    seqAnchor: 1,
    versionAnchor: 1,
    kind: 'variableSet',
    payload: const <String, Object?>{'name': 'hp', 'value': 80},
    inverse: const <String, Object?>{'name': 'hp', 'value': 100},
    createdAt: _now,
  );
  rt.progress.recordEvent(
    id: 'pe-2-$label',
    storyId: storyId,
    branchId: b2Id,
    seqAnchor: 2,
    versionAnchor: 2,
    kind: 'branchOnly',
    payload: const <String, Object?>{'note': '只在支线'},
    createdAt: _now.add(const Duration(seconds: 1)),
  );

  rt.auxiliary.insertBannedPhrase(
    id: 'bp-story-$label',
    scope: 'story',
    scopeId: storyId,
    storyId: storyId,
    phrase: '空气仿佛凝固',
    note: '高频套话',
    createdAt: _now,
  );
  rt.auxiliary.insertBannedPhrase(
    id: 'bp-off-$label',
    scope: 'story',
    scopeId: storyId,
    storyId: storyId,
    phrase: '嘴角勾起一抹',
    note: '',
    createdAt: _now.add(const Duration(seconds: 2)),
  );
  rt.auxiliary.setBannedPhraseEnabled('bp-off-$label', false);
  rt.auxiliary.insertBannedPhrase(
    id: 'bp-global',
    scope: 'global',
    scopeId: '',
    phrase: '全局黑名单词',
    createdAt: _now,
  );

  return _Fixture(
    db,
    rt,
    rt.stories.byId(storyId)!,
    settings,
    cardJson,
    rt.stories.branchById(b1Id)!,
    rt.stories.branchById(b2Id)!,
  );
}

Map<String, Object?> _deepMapCopy(Map<String, Object?> source) =>
    jsonDecode(jsonEncode(source)) as Map<String, Object?>;

void main() {
  late Directory tempDir;
  setUp(() => tempDir = Directory.systemTemp.createTempSync('aster_backup_v11_'));
  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('v11 完整备份恢复到全新内存库：全部 v11 配置与原文/swipe 快照往返一致', () async {
    final _Fixture src = await _seed(tempDir, 'src');
    addTearDown(src.db.close);
    final Map<String, Object?> bundle = BackupService(src.rt).exportStory(src.story.id).toJson();

    // 结构形态核对：预设/正则 toRow map、纯 JSON 事件、原文快照。
    expect(bundle['presets'], isA<List<Object?>>());
    expect(bundle['branchVariables'], isA<Map<String, Object?>>());
    expect((bundle['progressEvents']! as List<Object?>).first, isA<Map<String, Object?>>());
    final Map<String, Object?> firstEvent =
        ((bundle['progressEvents']! as List<Object?>).first! as Map).cast<String, Object?>();
    expect(firstEvent['payload'], isA<Map<String, Object?>>(),
        reason: 'progressEvents 导出解码后的对象而非字符串');

    // 备份 JSON 绝不携带 secret。
    final String encoded = jsonEncode(bundle);
    expect(encoded, isNot(contains(_secretValue)));
    expect(encoded, isNot(contains('sec-ref-1')), reason: 'providers.secret_ref 指针也不进入故事备份');

    final AppDatabase db2 = AppDatabase.inMemory();
    addTearDown(db2.close);
    final AppRuntime rt2 = AppRuntime.fromDatabase(
      db2,
      clock: FixedClock(_now),
      secrets: MemorySecretStore(),
      newId: _SeqIds('dst_').call,
      pluginRoot: p.join(tempDir.path, 'dst_plugins'),
    );

    // 不手动包 db.write，直接调用服务。
    final RestoreSummary summary = BackupRestoreService(rt2).restoreStories(
      <Map<String, Object?>>[bundle],
      imageDir: p.join(tempDir.path, 'restored-images-1'),
    );
    expect(summary.stories, 1);

    final Story restored = rt2.stories.recent(limit: 10).single;
    expect(restored.id, isNot(src.story.id));
    expect(restored.title, src.story.title);
    expect(jsonEncode(restored.settings.toJson()), jsonEncode(src.settings.toJson()),
        reason: 'StorySettings 全字段（含 activePresetId 与未知设置 bag）必须往返一致');
    expect(restored.settings.promptMode, PromptMode.tavernCompat);
    expect(restored.settings.stateWriteMode, StateWriteMode.confirm);
    expect(restored.settings.activePresetId, 'preset-story-1');

    // 角色 cardJson 与 lore 新字段
    final Character rc = rt2.worlds.characters(restored.worldId).singleWhere((c) => c.name == '林合');
    expect(rc.cardJson, src.cardJson);
    expect(rc.extra['legacyExtra'], 'keep');
    final List<LoreEntry> rl =
        rt2.worlds.lore(restored.worldId, storyId: restored.id, onlyEnabled: false);
    final LoreEntry lore = rl.singleWhere((e) => e.title == '雾港规则');
    expect(lore.useRegex, isTrue);
    expect(lore.injectionRole, 'assistant');
    expect(lore.budgetProtected, isTrue);
    expect(lore.insertionOrder, 17);
    expect(lore.caseSensitive, isTrue);
    expect(lore.matchWholeWords, isTrue);

    // 多分支变量互不串
    final List<Branch> rBranches = rt2.stories.branches(restored.id, includeArchived: true);
    final Branch rb1 = rBranches.singleWhere((b) => b.name == '主线');
    final Branch rb2 = rBranches.singleWhere((b) => b.name == '分歧支线');
    expect(rt2.progress.variables(rb1.id), <String, Object?>{
      'hp': 80,
      'loc': '码头',
      'tags': <Object?>['wet', 'night'],
    });
    expect(rt2.progress.variables(rb2.id), <String, Object?>{'hp': 15, 'loc': '仓库'});

    // 原文 message 与 swipes
    final List<Message> rMessages = rt2.messages.tail(branchId: rb1.id, limit: 10);
    expect(rMessages, hasLength(2));
    final Message mRaw = rMessages.firstWhere((m) => m.content.contains('原始未加工台词'));
    expect(mRaw.rawProseAvailable, isTrue);
    expect(mRaw.meta['origin'], 'raw-model');
    expect(mRaw.reasoning, '思考内容A');
    expect(
        segmentsToJson(mRaw.segments),
        segmentsToJson(const <NarrativeSegment>[
          NarrativeSegment.dialogue('原始未加工台词', speakerId: 'c1', speakerName: '林合', emotion: '冷淡'),
          NarrativeSegment.narration('雨声未停。'),
        ]));

    final Message mWithSwipes = rMessages.firstWhere((m) => m.content == '当前激活候选1');
    expect(mWithSwipes.activeSwipeIndex, 1);
    final List<MessageSwipe> rSwipes = rt2.swipes.forMessage(mWithSwipes.id);
    expect(rSwipes, hasLength(3));

    final MessageSwipe rs0 = rSwipes[0];
    expect(rs0.swipeIndex, 0);
    expect(rs0.content, '林合：「候选0原文」');
    expect(rs0.reasoning, 'r0');
    expect(rs0.statePatchId, 'sp-0');
    expect(rs0.patchId, 'p-0');
    expect(rs0.effectivePatchId, 'p-0');
    expect(rs0.stateSnapshotSeq, 4);
    expect(rs0.rawProseAvailable, isTrue);
    expect(rs0.meta['slot'], 0);
    expect(rs0.turnId, isNull, reason: 'turn 不恢复，swipe.turnId 必须传 null');
    expect(rs0.stateSnapshotId, isNotNull);
    expect(rs0.stateSnapshotId, isNot('snap-cand-0-src'));
    final Map<String, Object?> snap0Row = db2.queryOne(
      'SELECT * FROM state_snapshots WHERE id = ?',
      <Object?>[rs0.stateSnapshotId],
    )!;
    expect(snap0Row['version'], 0);
    expect(snap0Row['reason'], 'swipe-candidate');
    final StoryState st0 = rt2.states.byId(rs0.stateSnapshotId!)!;
    expect(st0.root, <String, Object?>{
      'scene': <String, Object?>{'weather': '暴雨', 'tension': 9},
    });
    expect(st0.revision, 5);

    final MessageSwipe rs1 = rSwipes[1];
    expect(rs1.patchId, isNull);
    expect(rs1.effectivePatchId, 'sp-1');
    expect(rs1.stateSnapshotSeq, 5);
    expect(rs1.rawProseAvailable, isTrue);
    expect(rs1.stateSnapshotId, isNotNull);
    expect(rs1.stateSnapshotId, isNot(rs0.stateSnapshotId), reason: '不同候选不得共用同一个新快照');
    final StoryState st1 = rt2.states.byId(rs1.stateSnapshotId!)!;
    expect(st1.root, <String, Object?>{
      'scene': <String, Object?>{'weather': '放晴', 'tension': 2},
    });
    expect(st1.revision, 6);

    final MessageSwipe rs2 = rSwipes[2];
    expect(rs2.content, '无快照候选2');
    expect(rs2.stateSnapshotId, isNull, reason: '原本无快照的候选不得错绑别的快照');
    expect(rs2.meta['plain'], isTrue);

    // 预设（含非默认与 v11 字段）
    final Preset rp = rt2.presets.byId('preset-story-1')!;
    expect(rp, isNotNull);
    expect(rp.storyId, restored.id, reason: '故事预设的 story_id 映射到新故事');
    expect(rp.isDefault, isFalse);
    expect(rp.promptOrder, <String>['main', 'chatHistory']);
    expect(rp.promptOrderGroups, <String, Object?>{
      'g1': <String, Object?>{'enabled': true},
    });
    expect(rp.samplingJson, <String, Object?>{'temperature': 0.66, 'top_p': 0.88});
    expect(rp.rawExtensions, <String, Object?>{
      'spreset': <String, Object?>{
        'params': <Object?>[1, 2]
      },
    });
    expect(rp.source, 'tavernImport');
    expect(rp.revision, 7);
    expect(rp.blocks, hasLength(2));
    expect(rp.prefill, '好，');
    expect(rt2.presets.byId(restored.settings.activePresetId!), isNotNull);

    final Preset rgp = rt2.presets.byId('preset-global-1')!;
    expect(rgp.storyId, isNull, reason: '全局预设 story_id 保持 null');
    expect(rgp.promptOrder, <String>['main']);

    // 正则新字段
    final List<RegexRule> rRules = rt2.regexes.forStory(restored.id);
    final RegexRule rrx = rRules.firstWhere((r) => r.name == '输出正则');
    expect(rrx.storyId, restored.id);
    expect(rrx.placement, 'prompt_custom');
    expect(rrx.effectivePlacement, 'prompt_custom');
    expect(rrx.promptOnly, isTrue);
    expect(rrx.displayOnly, isFalse);
    expect(rrx.minDepth, 2);
    expect(rrx.maxDepth, 9);
    expect(rrx.runOnEdit, isTrue);
    expect(rrx.substituteRegex, 2);
    expect(rrx.sourceJson, <String, Object?>{'scriptName': '来源名'});
    final RegexRule rgrx = rRules.firstWhere((r) => r.name == '全局正则');
    expect(rgrx.storyId, isNull);
    expect(rgrx.effectivePlacement, 'input', reason: 'placement 为空时兼容 stage');

    // progressEvents：branchId 重映射、生成新 id、payload/inverse 准确
    final List<Map<String, Object?>> rEvents1 = rt2.progress.eventsAfter(rb1.id, 0);
    expect(rEvents1, hasLength(1));
    expect(rEvents1.single['branchId'], rb1.id);
    expect(rEvents1.single['id'], isNot('pe-1-src'));
    expect(rEvents1.single['kind'], 'variableSet');
    expect(rEvents1.single['seqAnchor'], 1);
    expect(rEvents1.single['payload'], <String, Object?>{'name': 'hp', 'value': 80});
    expect(rEvents1.single['inverse'], <String, Object?>{'name': 'hp', 'value': 100});
    final List<Map<String, Object?>> rEvents2 = rt2.progress.eventsAfter(rb2.id, 0);
    expect(rEvents2, hasLength(1));
    expect(rEvents2.single['kind'], 'branchOnly');

    // bannedPhrases：story scope 映射新 id，准确往返（含停用状态）；global 未被误混入
    final List<Map<String, Object?>> rBannedAll =
        rt2.auxiliary.bannedPhrases(scope: 'story', scopeId: restored.id, enabledOnly: false);
    expect(rBannedAll, hasLength(2));
    expect(rBannedAll.map((r) => r['phrase']).toSet(), <String>{'空气仿佛凝固', '嘴角勾起一抹'});
    for (final Map<String, Object?> b in rBannedAll) {
      expect(b['story_id'], restored.id);
      expect(b['scope_id'], restored.id);
    }
    final List<Map<String, Object?>> rBannedEnabled =
        rt2.auxiliary.bannedPhrases(scope: 'story', scopeId: restored.id);
    expect(rBannedEnabled.single['phrase'], '空气仿佛凝固');
    expect(rt2.auxiliary.bannedPhrases(scope: 'global', enabledOnly: false), isEmpty,
        reason: '故事备份只导出 story scope 条目，global 不被复制');
  });

  test('移除全部 v11 键的伪 v10 JSON bundle：默认值补齐且旧数据完整', () async {
    final _Fixture src = await _seed(tempDir, 'leg');
    addTearDown(src.db.close);
    final Map<String, Object?> legacy =
        _deepMapCopy(BackupService(src.rt).exportStory(src.story.id).toJson());

    for (final String k in <String>[
      'presets',
      'regexRules',
      'branchVariables',
      'progressEvents',
      'bannedPhrases',
      'activePresetId',
    ]) {
      legacy.remove(k);
    }

    final Map<String, Object?> storyJ = (legacy['story']! as Map).cast<String, Object?>();
    final Map<String, Object?> settingsJ = (storyJ['settings']! as Map).cast<String, Object?>();
    for (final String k in <String>[
      'promptMode',
      'activePresetId',
      'autoSwitchNewSwipe',
      'extraBody',
      'reasoningEffort',
      'primaryCharacterId',
      'pinnedSpeakerId',
      'povCharacterId',
      'outlineCompliance',
      'outlineAdvanced',
      'pacingStyle',
      'bannedPhraseScope',
      'suggestionsMode',
      'stateCardMappings',
      'cardSystemPromptMode',
      'authorNoteRole',
      'authorNoteDepth',
      'prefillPolicy',
    ]) {
      settingsJ.remove(k);
    }

    final Map<String, Object?> worldJ = (legacy['world']! as Map).cast<String, Object?>();
    for (final Object? c in worldJ['characters']! as List<Object?>) {
      (c! as Map).remove('cardJson');
    }
    for (final Object? l in worldJ['lore']! as List<Object?>) {
      final Map<Object?, Object?> lm = l! as Map<Object?, Object?>;
      lm.remove('useRegex');
      lm.remove('injectionRole');
      lm.remove('budgetProtected');
    }

    void stripMessageV11(Object? mObj) {
      final Map<Object?, Object?> m = mObj! as Map<Object?, Object?>;
      final Map<Object?, Object?> meta = (m['meta'] as Map?) ?? <Object?, Object?>{};
      meta.remove('rawProseAvailable');
      for (final Object? swObj in (m['swipes'] as List<Object?>?) ?? const <Object?>[]) {
        final Map<Object?, Object?> sw = swObj! as Map<Object?, Object?>;
        for (final String k in <String>[
          'statePatchId',
          'patchId',
          'stateSnapshotSeq',
          'turnId',
          'meta',
          'stateSnapshot',
          'stateSnapshotId',
        ]) {
          sw.remove(k);
        }
      }
    }

    for (final Object? m in legacy['messages']! as List<Object?>) {
      stripMessageV11(m);
    }
    for (final Object? b in legacy['branches']! as List<Object?>) {
      for (final Object? m in ((b! as Map)['messages']! as List<Object?>)) {
        stripMessageV11(m);
      }
    }

    final AppDatabase db2 = AppDatabase.inMemory();
    addTearDown(db2.close);
    final AppRuntime rt2 = AppRuntime.fromDatabase(
      db2,
      clock: FixedClock(_now),
      secrets: MemorySecretStore(),
      newId: _SeqIds('leg_dst_').call,
      pluginRoot: p.join(tempDir.path, 'leg_dst_plugins'),
    );

    // 不手动包 db.write
    final RestoreSummary summary = BackupRestoreService(rt2).restoreStories(
      <Map<String, Object?>>[legacy],
      imageDir: p.join(tempDir.path, 'leg-images'),
    );
    expect(summary.stories, 1);

    final Story restored = rt2.stories.recent(limit: 10).single;
    expect(restored.title, src.story.title);
    final StorySettings s = restored.settings;
    expect(s.promptMode, PromptMode.asterEnhanced, reason: '缺省 promptMode 必须是 asterEnhanced 保护旧行为');
    expect(s.activePresetId, isNull);
    expect(s.autoSwitchNewSwipe, isTrue);
    expect(s.extraBody, isEmpty);
    expect(s.reasoningEffort, isNull);
    expect(s.primaryCharacterId, isNull);
    expect(s.pinnedSpeakerId, isNull);
    expect(s.povCharacterId, isNull);
    expect(s.outlineCompliance, 'guided');
    expect(s.outlineAdvanced, <String, Object?>{
      'autoCompleteLowRisk': false,
      'remindOnOverdue': true,
      'rhythmHintEnabled': true,
    });
    expect(s.pacingStyle, 'balanced');
    expect(s.bannedPhraseScope, 'story');
    expect(s.suggestionsMode, 'auto');
    expect(s.stateCardMappings, isEmpty);
    expect(s.cardSystemPromptMode, 'mergeWithMain');
    expect(s.authorNoteRole, 'system');
    expect(s.authorNoteDepth, 4);
    expect(s.prefillPolicy, 'mapAssistant');
    expect(s.stateWriteMode, StateWriteMode.confirm, reason: '旧键保留原值');
    expect(s.temperature, src.settings.temperature);

    final Character rc = rt2.worlds.characters(restored.worldId).singleWhere((c) => c.name == '林合');
    expect(rc.cardJson, isEmpty);
    final LoreEntry lore = rt2.worlds
        .lore(restored.worldId, storyId: restored.id, onlyEnabled: false)
        .singleWhere((e) => e.title == '雾港规则');
    expect(lore.useRegex, isFalse);
    expect(lore.injectionRole, 'system');
    expect(lore.budgetProtected, isFalse);

    final Branch rb1 =
        rt2.stories.branches(restored.id, includeArchived: true).firstWhere((b) => b.isMain);
    final List<Message> rMessages = rt2.messages.tail(branchId: rb1.id, limit: 10);
    expect(rMessages, hasLength(2));
    expect(rMessages[0].content, contains('原始未加工台词'));
    expect(rMessages[0].segments, hasLength(2), reason: '老备份非空 segments 必须原样恢复');
    expect(rMessages[0].rawProseAvailable, isFalse);

    final List<MessageSwipe> rSwipes = rt2.swipes.forMessage(rMessages[1].id);
    expect(rSwipes, hasLength(3));
    expect(rSwipes[0].content, '林合：「候选0原文」');
    expect(rSwipes[0].segments, isNotEmpty);
    expect(rSwipes[0].patchId, isNull);
    expect(rSwipes[0].stateSnapshotSeq, isNull);
    expect(rSwipes[0].turnId, isNull);
    expect(rSwipes[0].stateSnapshotId, isNull);
    expect(rSwipes[0].rawProseAvailable, isFalse);

    for (final Branch b in rt2.stories.branches(restored.id, includeArchived: true)) {
      expect(rt2.progress.variables(b.id), isEmpty);
      expect(rt2.progress.eventsAfter(b.id, 0), isEmpty);
    }
    expect(rt2.auxiliary.bannedPhrases(scope: 'story', scopeId: restored.id, enabledOnly: false),
        isEmpty);
    expect(rt2.presets.byId('preset-story-1'), isNull);
    expect(rt2.regexes.forStory(restored.id).where((r) => r.name == '输出正则'), isEmpty);
  });

  test('StorySettings 默认值与未来未知键 round-trip，StateWriteMode.off 可用', () {
    expect(StorySettings.defaults.promptMode, PromptMode.asterEnhanced);
    expect(StorySettings.defaults.activePresetId, isNull);
    expect(StorySettings.defaults.outlineCompliance, 'guided');
    expect(StateWriteMode.values.map((e) => e.name),
        containsAll(<String>['autoCommit', 'confirm', 'off']));

    final Json raw = <String, Object?>{
      'stateWriteMode': 'off',
      'futureKnob': <String, Object?>{
        'nested': <Object?>[1, 'x']
      },
      'futureFlag': true,
    };
    final StorySettings parsed = StorySettings.fromJson(raw);
    expect(parsed.stateWriteMode, StateWriteMode.off);
    expect(parsed.extraSettings['futureKnob'], <String, Object?>{
      'nested': <Object?>[1, 'x'],
    });
    final StorySettings back = StorySettings.fromJson(parsed.toJson());
    expect(back.extraSettings, parsed.extraSettings);
    expect(back.stateWriteMode, StateWriteMode.off);

    final StorySettings cleared = parsed
        .copyWith(activePresetId: 'p1', reasoningEffort: 'low', primaryCharacterId: 'c1')
        .copyWith(
            clearActivePresetId: true, clearReasoningEffort: true, clearPrimaryCharacterId: true);
    expect(cleared.activePresetId, isNull);
    expect(cleared.reasoningEffort, isNull);
    expect(cleared.primaryCharacterId, isNull);
  });
}
