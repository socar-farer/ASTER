// 酒馆世界书/角色卡内嵌书的全方位适配回归：
// 1. selective / selectiveLogic / matchWholeWords / caseSensitive / extensions 解析；
// 2. scanner 触发逻辑与整词匹配；
// 3. 角色卡内嵌书导出再导入不丢字段，且世界书导出往返；
// 4. 内嵌书归属角色，删除角色后条目保留并解除归属；DAO 全字段往返。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/context/context_compiler.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/services/backup_restore_service.dart';
import 'package:aster_rp/core/services/backup_service.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/core/tavern/character_card.dart';
import 'package:aster_rp/core/tavern/character_card_export.dart';
import 'package:aster_rp/core/tavern/world_info.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/import/world_info_import.dart'
    show LoreWriteResult, writeLoreEntries;

final DateTime _t0 = DateTime.utc(2026, 12, 6, 10);

class _SeqIds {
  int _n = 0;
  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

({AppRuntime rt, String worldId, String storyId, String branchId}) _storyFixture(
  AppDatabase db, {
  StorySettings settings = const StorySettings(),
}) {
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    clock: FixedClock(_t0),
    secrets: MemorySecretStore(),
    newId: _SeqIds().call,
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
  return (rt: rt, worldId: worldId, storyId: storyId, branchId: branchId);
}

Message _reply(String id, String storyId, String branchId, int seq, String content) => Message(
      id: id,
      storyId: storyId,
      branchId: branchId,
      seq: seq,
      role: MessageRole.narrator,
      content: content,
      createdAt: _t0.add(Duration(seconds: seq)),
    );

LoreEntry _lore({
  String id = 'l1',
  List<String> keys = const <String>['码头'],
  List<String> secondaryKeys = const <String>[],
  bool selective = true,
  int selectiveLogic = 0,
  bool caseSensitive = false,
  bool matchWholeWords = false,
}) =>
    LoreEntry(
      id: id,
      worldId: 'w1',
      title: '码头',
      content: '码头午夜关闭。',
      keys: keys,
      secondaryKeys: secondaryKeys,
      selective: selective,
      selectiveLogic: selectiveLogic,
      caseSensitive: caseSensitive,
      matchWholeWords: matchWholeWords,
    );

void main() {
  test('解析世界书/character_book 的 extensions 字段', () {
    final Map<String, Object?> raw = <String, Object?>{
      'key': <String>['码头'],
      'keysecondary': <String>['夜'],
      'content': '午夜关闭',
      'comment': '码头',
      'extensions': <String, Object?>{
        'selective': true,
        'selectiveLogic': 1,
        'probability': 55,
        'useProbability': true,
        'depth': 6,
        'position': 'at_depth',
        'case_sensitive': true,
        'match_whole_words': true,
        'exclude_recursion': true,
      },
    };
    final TavernLoreEntry? entry = parseLoreEntry(raw);
    expect(entry, isNotNull);
    expect(entry!.selective, isTrue);
    expect(entry.selectiveLogic, 1);
    expect(entry.probability, 55);
    expect(entry.depth, 6);
    expect(entry.position, kLorePositionAtDepth);
    expect(entry.caseSensitive, isTrue);
    expect(entry.matchWholeWords, isTrue);
    expect(entry.recursive, isFalse);

    final String card = jsonEncode(<String, Object?>{
      'spec': 'chara_card_v2',
      'spec_version': '2.0',
      'data': <String, Object?>{
        'name': '林合',
        'character_book': <String, Object?>{
          'name': '雾港设定',
          'entries': <Object?>[
            <String, Object?>{
              'keys': <String>['码头'],
              'secondary_keys': <String>['夜'],
              'content': '码头午夜关闭。',
              'comment': '码头',
              'position': 'before_char',
              'extensions': <String, Object?>{
                'probability': 40,
                'selectiveLogic': 2,
                'case_sensitive': true,
                'match_whole_words': true,
                'exclude_recursion': true,
              },
            },
          ],
        },
      },
    });
    final CharacterCard parsed = parseCharacterCardJson(card)!;
    final TavernLoreEntry inner = parsed.embeddedBook!.entries.single;
    expect(inner.position, kLorePositionBeforeChar);
    expect(inner.probability, 40);
    expect(inner.selectiveLogic, 2);
    expect(inner.caseSensitive, isTrue);
    expect(inner.matchWholeWords, isTrue);
    expect(inner.recursive, isFalse);
  });

  test('scanner：整词/大小写与四种 selectiveLogic', () {
    LoreEntry hit(
      String text, {
      required List<String> secondary,
      bool selective = true,
      int logic = 0,
      bool whole = false,
      bool caseSensitive = false,
    }) =>
        _lore(
          keys: <String>['Ann'],
          secondaryKeys: secondary,
          selective: selective,
          selectiveLogic: logic,
          matchWholeWords: whole,
          caseSensitive: caseSensitive,
        );

    final LoreScanResult wholeMiss = scanLore(
      entries: <LoreEntry>[hit('Anniversary', secondary: const <String>[], whole: true)],
      recent: const <Message>[],
      playerInput: 'Anniversary party',
    );
    expect(wholeMiss.selected, isEmpty, reason: '整词匹配不能让 Ann 命中 Anniversary');

    final LoreScanResult wholeHit = scanLore(
      entries: <LoreEntry>[hit('ann arrived', secondary: const <String>[], whole: true)],
      recent: const <Message>[],
      playerInput: 'ann arrived',
    );
    expect(wholeHit.selected, hasLength(1), reason: '非区分大小写时 ann 命中 Ann');

    final LoreScanResult caseMiss = scanLore(
      entries: <LoreEntry>[
        hit('ann', secondary: const <String>[], caseSensitive: true),
      ],
      recent: const <Message>[],
      playerInput: 'ann',
    );
    expect(caseMiss.selected, isEmpty);

    final LoreScanResult selectiveOff = scanLore(
      entries: <LoreEntry>[
        hit('Ann', secondary: <String>['night'], selective: false),
      ],
      recent: const <Message>[],
      playerInput: 'Ann came',
    );
    expect(selectiveOff.selected, hasLength(1), reason: '关闭 selective 后忽略次级触发词');

    final LoreScanResult andAny = scanLore(
      entries: <LoreEntry>[
        hit('Ann', secondary: <String>['night', 'rain'], logic: 0),
      ],
      recent: const <Message>[],
      playerInput: 'Ann night',
    );
    expect(andAny.selected, hasLength(1));

    final LoreScanResult notAllMiss = scanLore(
      entries: <LoreEntry>[
        hit('Ann', secondary: <String>['night', 'rain'], logic: 1),
      ],
      recent: const <Message>[],
      playerInput: 'Ann night rain',
    );
    expect(notAllMiss.selected, isEmpty, reason: 'NOT ALL 在全部命中时不应触发');

    final LoreScanResult notAllHit = scanLore(
      entries: <LoreEntry>[
        hit('Ann', secondary: <String>['night', 'rain'], logic: 1),
      ],
      recent: const <Message>[],
      playerInput: 'Ann night',
    );
    expect(notAllHit.selected, hasLength(1));

    final LoreScanResult notAnyHit = scanLore(
      entries: <LoreEntry>[
        hit('Ann', secondary: <String>['night', 'rain'], logic: 2),
      ],
      recent: const <Message>[],
      playerInput: 'Ann',
    );
    expect(notAnyHit.selected, hasLength(1), reason: 'NOT ANY 在全部未命中时应触发');

    final LoreScanResult notAnyMiss = scanLore(
      entries: <LoreEntry>[
        hit('Ann', secondary: <String>['night', 'rain'], logic: 2),
      ],
      recent: const <Message>[],
      playerInput: 'Ann rain',
    );
    expect(notAnyMiss.selected, isEmpty);

    final LoreScanResult andAllHit = scanLore(
      entries: <LoreEntry>[
        hit('Ann', secondary: <String>['night', 'rain'], logic: 3),
      ],
      recent: const <Message>[],
      playerInput: 'Ann night rain',
    );
    expect(andAllHit.selected, hasLength(1));

    final LoreScanResult andAllMiss = scanLore(
      entries: <LoreEntry>[
        hit('Ann', secondary: <String>['night', 'rain'], logic: 3),
      ],
      recent: const <Message>[],
      playerInput: 'Ann night',
    );
    expect(andAllMiss.selected, isEmpty);
  });

  test('角色卡内嵌书导出再解析保留全部字段，世界书导出可往返', () {
    final LoreEntry lore = LoreEntry(
      id: 'l1',
      worldId: 'w1',
      title: '码头',
      content: '码头午夜关闭。',
      keys: const <String>['码头'],
      secondaryKeys: const <String>['夜'],
      priority: 8,
      enabled: true,
      constant: false,
      caseSensitive: true,
      probability: 60,
      position: kLorePosAtDepth,
      depth: 3,
      recursive: false,
      insertionOrder: 7,
      selective: true,
      selectiveLogic: 3,
      matchWholeWords: true,
      characterId: 'c1',
    );
    final Character character = Character(
      id: 'c1',
      worldId: 'w1',
      name: '林合',
      extra: const <String, Object?>{'worldBookName': '雾港设定'},
    );
    final World world = World(
      id: 'w1',
      title: '雾港',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: _t0,
      updatedAt: _t0,
    );
    final CharacterCardExport export = CharacterCardExport(
      character: character,
      world: world,
      lore: <LoreEntry>[lore],
    );
    final CharacterCard? parsed = parseCharacterCardJson(export.toJson());
    expect(parsed, isNotNull);
    expect(parsed!.embeddedBook?.name, '雾港设定');
    final TavernLoreEntry e = parsed.embeddedBook!.entries.single;
    expect(e.keys, <String>['码头']);
    expect(e.secondaryKeys, <String>['夜']);
    expect(e.selective, isTrue);
    expect(e.selectiveLogic, 3);
    expect(e.probability, 60);
    expect(e.position, kLorePositionAtDepth);
    expect(e.depth, 3);
    expect(e.recursive, isFalse);
    expect(e.insertionOrder, 7);
    expect(e.caseSensitive, isTrue);
    expect(e.matchWholeWords, isTrue);

    final String worldJson = exportWorldInfoJson(TavernWorldInfo(
      name: '雾港',
      entries: <TavernLoreEntry>[
        TavernLoreEntry(
          keys: const <String>['码头'],
          secondaryKeys: const <String>['夜'],
          content: '午夜关闭',
          name: '码头',
          selective: true,
          selectiveLogic: 3,
          probability: 60,
          position: kLorePositionAtDepth,
          depth: 3,
          recursive: false,
          insertionOrder: 7,
          caseSensitive: true,
          matchWholeWords: true,
        ),
      ],
    ));
    final TavernWorldInfo back = parseWorldInfoJson(worldJson)!;
    final TavernLoreEntry w = back.entries.single;
    expect(w.selectiveLogic, 3);
    expect(w.probability, 60);
    expect(w.insertionOrder, 7);
    expect(w.caseSensitive, isTrue);
    expect(w.matchWholeWords, isTrue);
    expect(w.recursive, isFalse);
  });

  test('内嵌书归属角色、DAO 全字段往返与删除角色解除归属', () {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final AppRuntime rt = AppRuntime.fromDatabase(
      db,
      clock: FixedClock(_t0),
      secrets: MemorySecretStore(),
    );
    addTearDown(rt.close);
    final World world = World(
      id: 'w1',
      title: '雾港',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: _t0,
      updatedAt: _t0,
    );
    rt.worlds.upsert(world);
    rt.worlds.upsertCharacter(Character(id: 'c1', worldId: 'w1', name: '林合'));

    final TavernLoreEntry imported = TavernLoreEntry(
      keys: const <String>['码头'],
      secondaryKeys: const <String>['夜'],
      content: '午夜关闭',
      name: '码头',
      probability: 70,
      position: kLorePositionAtDepth,
      depth: 2,
      recursive: false,
      insertionOrder: 5,
      selective: true,
      selectiveLogic: 2,
      caseSensitive: true,
      matchWholeWords: true,
    );
    final result = writeLoreEntries(
      rt,
      worldId: 'w1',
      entries: <TavernLoreEntry>[imported],
      characterId: 'c1',
    );
    expect(result.written, 1);
    final List<LoreEntry> linked = rt.worlds.loreOfCharacter('c1');
    expect(linked, hasLength(1));
    final LoreEntry stored = linked.single;
    expect(stored.selectiveLogic, 2);
    expect(stored.probability, 70);
    expect(stored.position, kLorePositionAtDepth);
    expect(stored.depth, 2);
    expect(stored.recursive, isFalse);
    expect(stored.insertionOrder, 5);
    expect(stored.caseSensitive, isTrue);
    expect(stored.matchWholeWords, isTrue);
    expect(stored.characterId, 'c1');

    rt.worlds.deleteCharacter('c1');
    final List<LoreEntry> all = rt.worlds.lore('w1', onlyEnabled: false);
    expect(all, hasLength(1), reason: '删除角色不应把世界书条目一起删掉');
    expect(all.single.characterId, isNull);
    expect(all.single.keys, <String>['码头']);
  });

  test('备份恢复保留世界书条目与新匹配字段，并重映射角色归属', () {
    final Directory temp = Directory.systemTemp.createTempSync('aster_lore_backup_');
    addTearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final AppRuntime src = AppRuntime.fromDatabase(
      db,
      clock: FixedClock(_t0),
      secrets: MemorySecretStore(),
    );
    addTearDown(src.close);
    final World world = World(
      id: 'w1',
      title: '雾港',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: _t0,
      updatedAt: _t0,
    );
    src.worlds.upsert(world);
    final String personaId = src.newId();
    src.worlds.upsertPersona(Persona(id: personaId, worldId: 'w1', name: '我'));
    final String charId = src.newId();
    src.worlds.upsertCharacter(Character(id: charId, worldId: 'w1', name: '林合'));
    final String storyId = src.newId();
    final String branchId = src.newId();
    src.stories.create(
      Story(
        id: storyId,
        worldId: 'w1',
        title: '雨夜',
        personaId: personaId,
        activeBranchId: branchId,
        createdAt: _t0,
        updatedAt: _t0,
      ),
      Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: _t0),
    );
    src.worlds.upsertLore(LoreEntry(
      id: src.newId(),
      worldId: 'w1',
      title: '码头',
      content: '午夜关闭',
      keys: const <String>['码头'],
      secondaryKeys: const <String>['夜'],
      probability: 55,
      position: kLorePosAtDepth,
      depth: 3,
      insertionOrder: 7,
      selectiveLogic: 3,
      matchWholeWords: true,
      caseSensitive: true,
      characterId: charId,
    ));
    src.worlds.upsertLore(LoreEntry(
      id: src.newId(),
      worldId: 'w1',
      title: '仅本故事',
      content: '故事覆盖',
      keys: const <String>['覆盖'],
      storyId: storyId,
    ));

    final Map<String, Object?> bundle =
        BackupService(src).exportStory(storyId).toJson();
    final AppDatabase db2 = AppDatabase.inMemory();
    addTearDown(db2.close);
    final AppRuntime dst = AppRuntime.fromDatabase(
      db2,
      clock: FixedClock(_t0),
      secrets: MemorySecretStore(),
      pluginRoot: p.join(temp.path, 'plugins'),
    );
    addTearDown(dst.close);
    db2.write(() {
      BackupRestoreService(dst).restoreStories(
        <Map<String, Object?>>[bundle],
        imageDir: p.join(temp.path, 'images'),
      );
    });
    final Story restored = dst.stories.recent(limit: 10).single;
    final Character restoredChar = dst.worlds.characters(restored.worldId).single;
    final List<LoreEntry> lore = dst.worlds.lore(
      restored.worldId,
      storyId: restored.id,
      onlyEnabled: false,
    );
    expect(lore, hasLength(2));
    final LoreEntry dock = lore.firstWhere((LoreEntry e) => e.title == '码头');
    expect(dock.probability, 55);
    expect(dock.position, kLorePosAtDepth);
    expect(dock.depth, 3);
    expect(dock.insertionOrder, 7);
    expect(dock.selectiveLogic, 3);
    expect(dock.matchWholeWords, isTrue);
    expect(dock.caseSensitive, isTrue);
    expect(dock.characterId, restoredChar.id, reason: '角色归属要重映射到新角色 id');
    final LoreEntry scoped = lore.firstWhere((LoreEntry e) => e.title == '仅本故事');
    expect(scoped.storyId, restored.id, reason: '故事级覆盖必须绑定到恢复后的故事');
  });

  test('导入世界书后，条目正文进入实际编译的提示词（关键词/常驻/深度/禁用）', () {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final f = _storyFixture(db);
    addTearDown(f.rt.close);

    final String json = jsonEncode(<String, Object?>{
      'name': '雾港世界书',
      'entries': <String, Object?>{
        '0': <String, Object?>{
          'key': <String>['码头'],
          'content': '码头午夜关闭，雾号在十一点响起。',
          'comment': '码头',
          'position': 0,
          'priority': 10,
          'order': 1,
        },
        '1': <String, Object?>{
          'key': <String>['灯塔'],
          'content': '灯塔管理员是独眼老人。',
          'comment': '灯塔',
          'position': 1,
          'priority': 8,
          'order': 2,
        },
        '2': <String, Object?>{
          'key': <String>[],
          'content': '港口常年起雾。',
          'comment': '常驻',
          'constant': true,
          'position': 'after_char',
        },
        '3': <String, Object?>{
          'key': <String>['码头'],
          'content': '码头下有走私隧道。',
          'comment': '深处',
          'position': 4,
          'depth': 1,
        },
        '4': <String, Object?>{
          'key': <String>['码头'],
          'content': '这条已禁用不应出现。',
          'comment': '禁用',
          'disable': true,
        },
        '5': <String, Object?>{
          'key': <String>['教堂'],
          'content': '教堂钟楼终年不响。',
          'comment': '未命中',
        },
      },
    });
    final TavernWorldInfo book = parseWorldInfoJson(json)!;
    expect(book.entries, hasLength(6));
    final LoreWriteResult written =
        writeLoreEntries(f.rt, worldId: f.worldId, entries: book.entries);
    expect(written.written, 6);

    final StorySession session =
        StorySession(f.rt, story: f.rt.stories.byId(f.storyId)!)..load();
    final CompiledPrompt prompt = session.preview('我走到码头，雾很大。');
    expect(prompt.messages.first.role, 'system');
    final String system = prompt.messages.first.content;
    expect(system, contains('[码头]'));
    expect(system, contains('码头午夜关闭，雾号在十一点响起。'));
    expect(system, contains('[常驻]'));
    expect(system, contains('港口常年起雾。'));
    expect(system, isNot(contains('灯塔管理员是独眼老人。')),
        reason: '关键词未命中的条目不应输出');
    expect(system, isNot(contains('这条已禁用不应出现。')));
    expect(system, isNot(contains('教堂钟楼终年不响。')));
    expect(system, isNot(contains('码头下有走私隧道。')),
        reason: 'at_depth 条目不能混进静态前缀');
    expect(
      prompt.messages
          .skip(1)
          .any((PromptMessage m) =>
              m.role == 'system' && m.content.contains('码头下有走私隧道。')),
      isTrue,
      reason: 'at_depth 条目必须作为独立 system 消息进入转录区',
    );

    // 最近对话命中关键词时，条目也应被触发。
    f.rt.messages.insert(_reply('m1', f.storyId, f.branchId, 1, '远处的灯塔亮了一下。'));
    final StorySession second =
        StorySession(f.rt, story: f.rt.stories.byId(f.storyId)!)..load();
    final CompiledPrompt next = second.preview('我继续往前走。');
    expect(next.messages.first.content, contains('[灯塔]'));
    expect(next.messages.first.content, contains('灯塔管理员是独眼老人。'));
  });

  test('角色卡内嵌 character_book 导入后进入故事提示词', () {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final f = _storyFixture(db);
    addTearDown(f.rt.close);

    final String cardJson = jsonEncode(<String, Object?>{
      'spec': 'chara_card_v2',
      'spec_version': '2.0',
      'data': <String, Object?>{
        'name': '林合',
        'description': '雨港警探',
        'character_book': <String, Object?>{
          'name': '雾港设定',
          'entries': <Object?>[
            <String, Object?>{
              'keys': <String>['警局'],
              'content': '警局档案室在三楼，钥匙由值班警员保管。',
              'comment': '警局',
              'enabled': true,
              'position': 'before_char',
            },
          ],
        },
      },
    });
    final CharacterCard card = parseCharacterCardJson(cardJson)!;
    final String characterId = f.rt.newId();
    f.rt.worlds.upsertCharacter(Character(
      id: characterId,
      worldId: f.worldId,
      name: card.name,
      persona: card.description,
    ));
    final LoreWriteResult result = writeLoreEntries(
      f.rt,
      worldId: f.worldId,
      entries: card.embeddedBook!.entries,
      characterId: characterId,
    );
    expect(result.written, 1);

    final StorySession session =
        StorySession(f.rt, story: f.rt.stories.byId(f.storyId)!)..load();
    final CompiledPrompt prompt = session.preview('我去警局查档案。');
    final String system = prompt.messages.first.content;
    expect(system, contains('[警局]'));
    expect(system, contains('警局档案室在三楼，钥匙由值班警员保管。'));
  });

  test('扫描深度为 0 时，常驻条目仍会输出', () {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final f = _storyFixture(db, settings: const StorySettings(lorebookScanDepth: 0));
    addTearDown(f.rt.close);

    final TavernWorldInfo book = parseWorldInfoJson(jsonEncode(<String, Object?>{
      'entries': <Object?>[
        <String, Object?>{
          'key': <String>[],
          'content': '港口常年起雾。',
          'comment': '常驻',
          'constant': true,
          'position': 'before_char',
        },
        <String, Object?>{
          'key': <String>['码头'],
          'content': '码头午夜关闭。',
          'comment': '码头',
          'position': 'before_char',
        },
      ],
    }))!;
    writeLoreEntries(f.rt, worldId: f.worldId, entries: book.entries);

    final StorySession session =
        StorySession(f.rt, story: f.rt.stories.byId(f.storyId)!)..load();
    final String system = session.preview('我走到码头。').messages.first.content;
    expect(system, contains('港口常年起雾。'), reason: '常驻条目不依赖历史扫描深度');
    expect(system, contains('码头午夜关闭。'), reason: '当前输入仍可触发关键词条目');
  });
}
