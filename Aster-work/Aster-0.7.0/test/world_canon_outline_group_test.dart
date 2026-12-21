// 世界/角色对故事的统一控制、酒馆扩展字段、大纲硬指标与群聊调度的回归。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sql;

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/context/context_compiler.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/outline.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/schema.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/group_chat.dart';
import 'package:aster_rp/core/services/outline_service.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/core/tavern/character_card.dart';
import 'package:aster_rp/core/tavern/character_card_export.dart';
import 'package:aster_rp/data/secrets.dart';

final DateTime _t0 = DateTime.utc(2026, 12, 5, 10);

class _SeqIds {
  int _n = 0;
  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

AppRuntime _runtime(AppDatabase db) => AppRuntime.fromDatabase(
      db,
      clock: FixedClock(_t0),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
    );

({AppRuntime rt, String worldId, String storyId, String branchId, String providerId})
    _storyFixture(AppDatabase db, {StorySettings settings = const StorySettings()}) {
  final AppRuntime rt = _runtime(db);
  final String worldId = rt.newId();
  rt.worlds.upsert(World(
    id: worldId,
    title: '雾港',
    premise: '雨夜码头',
    setting: '1927 年',
    rules: '没有超自然力量',
    tone: '冷硬',
    extra: <String, Object?>{'outlineTemplate': '雾港的旧案与码头工会的暗线'},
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
    state: StoryState.empty(),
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
      contextWindow: 8000,
      enabled: true,
      createdAt: _t0,
      updatedAt: _t0,
    ),
    at: _t0,
  );
  rt.auth.setGrant(
    storyId: storyId,
    providerId: providerId,
    category: DataCategory.chat,
    allowed: true,
    at: _t0,
  );
  return (rt: rt, worldId: worldId, storyId: storyId, branchId: branchId, providerId: providerId);
}

Message _reply(String id, String storyId, String branchId, int seq, String content,
        {MessageRole role = MessageRole.narrator}) =>
    Message(
      id: id,
      storyId: storyId,
      branchId: branchId,
      seq: seq,
      role: role,
      content: content,
      createdAt: _t0.add(Duration(seconds: seq)),
    );

void main() {
  test('v6 → v7 迁移：旧角色/大纲获得安全默认值，新字段可读写', () {
    final Directory temp = Directory.systemTemp.createTempSync('aster_v7_');
    addTearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });
    final String path = p.join(temp.path, 'v6.db');
    final sql.Database raw = sql.sqlite3.open(path);
    try {
      for (final Migration m in kMigrations.where((Migration m) => m.version <= 6)) {
        for (final String statement in m.statements) {
          raw.execute(statement);
        }
      }
      raw.execute('PRAGMA user_version = 6');
      raw.execute(
        "INSERT INTO worlds(id, title, created_at, updated_at) VALUES('w1', '雾港', 1, 1)",
      );
      raw.execute(
        "INSERT INTO stories(id, world_id, title, created_at, updated_at) VALUES('s1', 'w1', '雨夜', 1, 1)",
      );
      raw.execute(
        "INSERT INTO characters(id, world_id, name) VALUES('c1', 'w1', '林合')",
      );
      raw.execute(
        "INSERT INTO story_outlines(story_id, text, enabled, updated_at) VALUES('s1', '1. 开端', 1, 1)",
      );
    } finally {
      raw.dispose();
    }
    final AppDatabase db = AppDatabase.open(path);
    addTearDown(db.close);
    expect(db.db.userVersion, kSchemaVersion);
    final Map<String, Object?> character =
        db.queryOne('SELECT importance, aliases FROM characters WHERE id = ?', <Object?>['c1'])!;
    expect(character['importance'], 3);
    expect(character['aliases'], '[]');
    final Map<String, Object?> outline = db.queryOne(
      'SELECT min_turns, max_turns FROM story_outlines WHERE story_id = ?',
      <Object?>['s1'],
    )!;
    expect(outline['min_turns'], 0);
    expect(outline['max_turns'], 0);
  });

  test('世界大纲、角色重要度/别名落库，故事大纲硬限制可保存且不被改文本覆盖', () {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final f = _storyFixture(db);
    addTearDown(f.rt.close);

    final World world = f.rt.worlds.byId(f.worldId)!;
    expect(world.outline, contains('旧案'));
    f.rt.worlds.upsert(world.copyWith(outline: '新的世界主线'));
    expect(f.rt.worlds.byId(f.worldId)!.outline, '新的世界主线');

    f.rt.worlds.upsertCharacter(Character(
      id: 'c-core',
      worldId: f.worldId,
      name: '林合',
      importance: 5,
      aliases: const <String>['老林', '林队'],
    ));
    final Character stored = f.rt.worlds.characterById('c-core')!;
    expect(stored.importance, 5);
    expect(stored.aliases, <String>['老林', '林队']);
    expect(stored.mentionNames, containsAll(<String>['林合', '老林', '林队']));

    final OutlineService service = f.rt.outlineService;
    service.setText(f.storyId, '1. 开端\n2. 结局');
    service.setHardLimits(f.storyId, minTurns: 2, maxTurns: 5);
    expect(service.outline(f.storyId)!.minTurns, 2);
    expect(service.outline(f.storyId)!.maxTurns, 5);
    service.setText(f.storyId, '1. 新开端\n2. 结局');
    expect(service.outline(f.storyId)!.minTurns, 2, reason: '改文本不得清掉硬指标');
    expect(service.outline(f.storyId)!.maxTurns, 5);
    service.setHardLimits(f.storyId, maxTurns: 1);
    expect(service.outline(f.storyId)!.maxTurns, 2, reason: '上限不能小于下限');
  });

  test('提示词注入世界大纲、角色完整档案、重要度排序与一致性契约', () async {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final f = _storyFixture(db);
    addTearDown(f.rt.close);
    f.rt.worlds.upsertCharacter(Character(
      id: 'c-core',
      worldId: f.worldId,
      name: '林合',
      role: '警探',
      persona: '雨港警局的年轻警探',
      appearance: '深色风衣，左眉有旧疤',
      goals: const <String>['查清码头旧案'],
      forbidden: const <String>['绝不抛弃搭档'],
      speechStyle: '寡言、克制',
      speechExamples: const <String>['「你迟到了。」'],
      importance: 5,
      aliases: const <String>['老林'],
      extra: const <String, Object?>{
        'scenario': '雨夜档案室',
        'systemPrompt': '保持冷硬派叙述。',
        'postHistoryInstructions': '不要替玩家做决定。',
        'depthPrompt': <String, Object?>{'prompt': '保持冷静', 'depth': 2},
      },
    ));
    f.rt.worlds.upsertCharacter(Character(
      id: 'c-minor',
      worldId: f.worldId,
      name: '阿鸢',
      persona: '码头茶摊的帮工',
      importance: 1,
      sortOrder: 0,
    ));

    final Story story = f.rt.stories.byId(f.storyId)!;
    final World world = f.rt.worlds.byId(f.worldId)!;
    final List<Character> cast = f.rt.worlds.characters(f.worldId);
    final CompiledPrompt prompt = const ContextCompiler().compile(CompileRequest(
      story: story,
      world: world,
      characters: cast,
      persona: f.rt.worlds.personas(f.worldId).first,
      state: StoryState.empty(),
      transcript: const <Message>[],
      playerInput: '我推门进去。',
      activeSpeaker: cast.firstWhere((Character c) => c.id == 'c-core'),
    ));
    final String system = prompt.messages.first.content;
    expect(system, contains('雾港的旧案与码头工会的暗线'), reason: '世界大纲必须进入提示词');
    expect(system, contains('角色一致性优先'));
    expect(system, contains('核心角色不可被配角顶替'));
    expect(system, contains('老林'), reason: '别名要进入角色档案');
    expect(system, contains('深色风衣'), reason: '外貌进入档案');
    expect(system, contains('查清码头旧案'), reason: '角色目标进入档案');
    expect(system, contains('绝不抛弃搭档'), reason: '行为禁区进入档案');
    expect(system, contains('「你迟到了。」'), reason: '主视角角色带台词样本');
    expect(system, contains('雨夜档案室'));
    expect(system, contains('保持冷硬派叙述。'));
    expect(system.indexOf('林合'), lessThan(system.indexOf('阿鸢')),
        reason: '核心角色必须排在低重要度角色之前');

    // post_history_instructions / depth_prompt 走作者注入口，而不是被吞掉。
    final StorySession session =
        StorySession(f.rt, story: f.rt.stories.byId(f.storyId)!)..load();
    final CompiledPrompt preview = session.preview('我推门进去。');
    final String allSystem = preview.messages
        .where((PromptMessage m) => m.role == 'system')
        .map((PromptMessage m) => m.content)
        .join('\n');
    expect(allSystem, contains('角色历史后指令'));
    expect(allSystem, contains('不要替玩家做决定。'));
    expect(allSystem, contains('角色深度提示'));
    expect(allSystem, contains('保持冷静'));
  });

  test('酒馆角色卡扩展字段解析、重要度映射与导出往返', () {
    final String json = jsonEncode(<String, Object?>{
      'spec': 'chara_card_v2',
      'spec_version': '2.0',
      'data': <String, Object?>{
        'name': '莉亚',
        'description': '流浪剑士',
        'personality': '冷静',
        'scenario': '雨夜旅店',
        'first_mes': '你来了。',
        'nickname': '小莉',
        'talkativeness': 0.9,
        'fav': true,
        'group_only_greetings': <String>['群聊开场一'],
        'world': '旅店设定',
        'aliases': <String>['银剑'],
        'extensions': <String, Object?>{
          'depth_prompt': <String, Object?>{'prompt': '保持冷静', 'depth': 2},
        },
      },
    });
    final CharacterCard card = parseCharacterCardJson(json)!;
    expect(card.nickname, '小莉');
    expect(card.talkativeness, closeTo(0.9, 1e-9));
    expect(card.fav, isTrue);
    expect(card.groupOnlyGreetings, <String>['群聊开场一']);
    expect(card.worldBookName, '旅店设定');
    expect(card.aliases, containsAll(<String>['银剑', '小莉']));
    expect(card.depthPrompt?['prompt'], '保持冷静');
    expect(cardImportance(card), 5);
    expect(
      cardImportance(parseCharacterCardJson('{"name":"a","talkativeness":0.5}')!),
      3,
    );
    expect(
      cardImportance(parseCharacterCardJson('{"name":"a","talkativeness":0.1}')!),
      2,
    );

    final World realWorld = World(
      id: 'w1',
      title: '雾港',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: _t0,
      updatedAt: _t0,
    );
    final Character character = Character(
      id: 'c1',
      worldId: 'w1',
      name: '莉亚',
      importance: 5,
      aliases: const <String>['小莉', '银剑'],
      extra: <String, Object?>{
        'nickname': '小莉',
        'talkativeness': 0.9,
        'fav': true,
        'groupOnlyGreetings': const <String>['群聊开场一'],
        'worldBookName': '旅店设定',
        'depthPrompt': const <String, Object?>{'prompt': '保持冷静', 'depth': 2},
      },
    );
    final CharacterCardExport export =
        CharacterCardExport(character: character, world: realWorld);
    final CharacterCard? back = parseCharacterCardJson(export.toJson());
    expect(back, isNotNull);
    expect(back!.nickname, '小莉');
    expect(back.groupOnlyGreetings, <String>['群聊开场一']);
    expect(back.worldBookName, '旅店设定');
    expect(back.depthPrompt?['prompt'], '保持冷静');
    expect(back.aliases, containsAll(<String>['小莉', '银剑']));
    expect(back.talkativeness, closeTo(0.9, 1e-9));
    expect(back.fav, isTrue);
  });

  test('故事大纲硬指标：最少回合门禁、逾期警告与手动覆盖', () {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final f = _storyFixture(db);
    addTearDown(f.rt.close);
    final OutlineService service = f.rt.outlineService;
    service.replaceNodes(f.storyId, const <OutlineNodeDraft>[
      (title: '开端', detail: '雨夜命案'),
      (title: '结局', detail: '真相大白'),
    ]);
    service.setHardLimits(f.storyId, minTurns: 2, maxTurns: 3);
    final List<OutlineNode> nodes = service.nodes(f.storyId);

    f.rt.messages.insert(_reply('m1', f.storyId, f.branchId, 1, '第一段回应'));
    OutlineMetrics metrics = service.metrics(f.storyId, branchId: f.branchId, headSeq: 1);
    expect(metrics.repliesOnCurrent, 1);
    expect(metrics.minTurnsRemaining, 1);
    expect(metrics.canReportCompletion, isFalse);
    final String gated = service.digest(f.storyId, branchId: f.branchId, headSeq: 1);
    expect(gated, contains('硬指标'));
    expect(gated, contains('禁止输出'));
    expect(gated, isNot(contains('```outline')));
    final OutlineReportResult deferred =
        service.applyReport(f.storyId, '{"done":[1]}', seq: 1, branchId: f.branchId);
    expect(deferred.deferred, <int>[1]);
    expect(service.nodes(f.storyId).first.status, OutlineNodeStatus.pending);

    f.rt.messages.insert(_reply('m2', f.storyId, f.branchId, 2, '第二段回应'));
    metrics = service.metrics(f.storyId, branchId: f.branchId, headSeq: 2);
    expect(metrics.canReportCompletion, isTrue);
    final OutlineReportResult applied =
        service.applyReport(f.storyId, '{"done":[1]}', seq: 2, branchId: f.branchId);
    expect(applied.applied, <int>[1]);
    expect(service.nodes(f.storyId).first.status, OutlineNodeStatus.done);
    expect(service.nodes(f.storyId).first.completedSeq, 2);

    // 第二节点：连续 4 回合超过 maxTurns=3 → 逾期告警。
    for (int seq = 3; seq <= 6; seq += 1) {
      f.rt.messages.insert(_reply('m$seq', f.storyId, f.branchId, seq, '后续回应 $seq'));
    }
    metrics = service.metrics(f.storyId, branchId: f.branchId, headSeq: 6);
    expect(metrics.currentIndex, 2);
    expect(metrics.repliesOnCurrent, 4);
    expect(metrics.isOverdue, isTrue);
    final String overdue = service.digest(f.storyId, branchId: f.branchId, headSeq: 6);
    expect(overdue, contains('硬指标警告'));

    // 手动点完成永远不受门禁阻挡。
    service.setStatus(nodes[1].id, OutlineNodeStatus.done, atSeq: 3);
    expect(service.nodes(f.storyId)[1].status, OutlineNodeStatus.done);
  });

  test('群聊调度：别名点名、重要度加权、退场过滤与点名优先', () {
    final Character core = Character(
      id: 'core',
      worldId: 'w1',
      name: '林合',
      importance: 5,
      sortOrder: 10,
      aliases: const <String>['老林'],
    );
    final Character minor = Character(
      id: 'minor',
      worldId: 'w1',
      name: '阿鸢',
      importance: 1,
      sortOrder: 0,
    );
    final GroupChatScheduler scheduler = GroupChatScheduler();

    final SpeakerPlan byAlias = scheduler.plan(
      cast: <Character>[minor, core],
      recent: const <Message>[],
      playerInput: '老林，你怎么看？',
    );
    expect(byAlias.speakers.first.id, 'core');
    expect(byAlias.scores['core']!, greaterThan(byAlias.scores['minor']!));

    final SpeakerPlan byImportance = scheduler.plan(
      cast: <Character>[minor, core],
      recent: const <Message>[],
      playerInput: '接下来怎么办？',
    );
    expect(byImportance.speakers.first.id, 'core',
        reason: '无点名时核心角色应靠重要度领先');

    final SpeakerPlan away = scheduler.plan(
      cast: <Character>[minor, core],
      recent: const <Message>[],
      playerInput: '林合？',
      excludedCharacterIds: <String>{'core'},
    );
    expect(away.scores.containsKey('core'), isFalse);
    expect(away.speakers.map((Character c) => c.id), isNot(contains('core')));

    final List<Message> said = <Message>[
      Message(
        id: 'm1',
        storyId: 's1',
        branchId: 'b1',
        seq: 1,
        role: MessageRole.character,
        content: '……',
        characterId: 'core',
        createdAt: _t0,
      ),
    ];
    final SpeakerPlan pinned = scheduler.plan(
      cast: <Character>[core, minor],
      recent: said,
      playerInput: '',
      preferredSpeakerId: 'core',
    );
    expect(pinned.speakers.first.id, 'core',
        reason: '玩家点名可以覆盖「上一位发言者不连任」的交换规则');

    expect(StorySettings.fromJson(<String, Object?>{'groupMaxSpeakers': 9}).groupMaxSpeakers, 4);
    expect(StorySettings.fromJson(<String, Object?>{'groupMaxSpeakers': 0}).groupMaxSpeakers, 1);
    expect(StorySettings.defaults.groupMaxSpeakers, 3);
  });
}
