// 0.7.0 回归：对话内可编辑状态栏、世界观整体设定条目、无大纲叙事引导。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/context/context_compiler.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/worlds_dao.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/backup_restore_service.dart';
import 'package:aster_rp/core/services/backup_service.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/core/tavern/world_info.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/import/world_info_import.dart' show writeLoreEntries;
import 'package:aster_rp/features/play/status_bar.dart';
import 'package:aster_rp/l10n/strings.dart';

final DateTime _t0 = DateTime.utc(2026, 12, 10, 10);

class _SeqIds {
  int _n = 0;

  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

({AppRuntime rt, AppDatabase db, String worldId, String storyId, String branchId}) _fixture() {
  final AppDatabase db = AppDatabase.inMemory();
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
      'scene': <String, Object?>{
        'location': '港口档案室',
        'time': '第三个雨夜',
        'weather': '暴雨',
      },
    }),
    reason: 'bootstrap',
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
  return (rt: rt, db: db, worldId: worldId, storyId: storyId, branchId: branchId);
}

void main() {
  test('状态栏设置可往返：默认字段、自定义空列表与开关', () {
    const StorySettings custom = StorySettings(
      statusBarEnabled: false,
      statusBarItems: <StatusBarItem>[
        StatusBarItem(label: '地点', path: 'scene.location'),
        StatusBarItem(label: '金钱', path: 'player.gold'),
      ],
      statusBarItemsCustomized: true,
    );
    final StorySettings back = StorySettings.fromJson(custom.toJson());
    expect(back.statusBarEnabled, isFalse);
    expect(back.statusBarItemsCustomized, isTrue);
    expect(back.statusBarItems.map((StatusBarItem e) => e.path),
        <String>['scene.location', 'player.gold']);
    expect(back.effectiveStatusBarItems.length, 2);

    expect(StorySettings.defaults.effectiveStatusBarItems.length,
        kDefaultStatusBarItems.length);
    final StorySettings empty = StorySettings.defaults.copyWith(
      statusBarItems: const <StatusBarItem>[],
      statusBarItemsCustomized: true,
    );
    expect(empty.effectiveStatusBarItems, isEmpty,
        reason: '显式清空字段后不能再回落默认列表');

    // 非法路径和重复路径在反序列化时被丢弃，不污染设置。
    final StorySettings sanitized = StorySettings.fromJson(<String, Object?>{
      'statusBarItems': <Object?>[
        <String, Object?>{'label': '坏', 'path': 'bad path'},
        <String, Object?>{'label': '地点', 'path': 'scene.location'},
        <String, Object?>{'label': '重复', 'path': 'scene.location'},
      ],
      'statusBarItemsCustomized': true,
    });
    expect(sanitized.statusBarItems.length, 1);
    expect(sanitized.statusBarItems.single.label, '地点');
  });

  test('状态栏值解析保留已有类型，空串表示清除', () {
    expect(parseStatusBarValue('  42 ', existing: 1), 42);
    expect(parseStatusBarValue('3.5', existing: 1.0), 3.5);
    expect(parseStatusBarValue('是', existing: false), isTrue);
    expect(parseStatusBarValue('false', existing: true), isFalse);
    expect(parseStatusBarValue('暴雨', existing: '晴'), '暴雨');
    expect(parseStatusBarValue('', existing: '晴'), isNull);
    expect(parseStatusBarValue('7', existing: null), 7);
  });

  test('用户从状态栏改状态：写快照、抬版本、记录 user 补丁，留空可清除', () {
    final f = _fixture();
    addTearDown(() {
      f.rt.close();
      f.db.close();
    });
    final StorySession session =
        StorySession(f.rt, story: f.rt.stories.byId(f.storyId)!)..load();
    final int before = session.state.revision;

    session.setUserStateValue('scene.location', '码头栈桥');
    expect(session.state.readString('scene.location'), '码头栈桥');
    expect(session.state.revision, before + 1);
    expect(f.rt.stories.branchById(f.branchId)!.headVersion, 1);
    final StoryState? latest = f.rt.states.latest(f.branchId);
    expect(latest!.readString('scene.location'), '码头栈桥');
    final List<Map<String, Object?>> patches =
        f.rt.states.patchesForBranch(f.branchId);
    expect(patches.first['source'], 'user');
    expect(patches.first['applied'], 1);

    session.setUserStateValue('scene.location', '   ');
    expect(session.state.read('scene.location'), isNull,
        reason: '留空应当清除该状态字段');
    expect(f.rt.stories.branchById(f.branchId)!.headVersion, 2);

    expect(
      () => session.setUserStateValue('bad path', 'x'),
      throwsA(isA<Object>()),
    );
  });

  test('世界观整体设定是常驻传说条目，进入上下文并位于普通词条之前', () {
    final f = _fixture();
    addTearDown(() {
      f.rt.close();
      f.db.close();
    });
    final String worldviewId = WorldDao.worldviewId(f.worldId);
    f.rt.worlds.upsertLore(LoreEntry(
      id: worldviewId,
      worldId: f.worldId,
      title: '世界观整体设定',
      content: '雾港由码头工会与港务局共同控制，夜里禁止航行。',
      priority: 9,
      constant: true,
      position: kLorePosBeforeChar,
      insertionOrder: 0,
      selective: false,
    ));
    f.rt.worlds.upsertLore(LoreEntry(
      id: 'lore-extra',
      worldId: f.worldId,
      title: '账本',
      content: '账本最后一页被撕掉了。',
      keys: const <String>['账本'],
    ));
    final LoreEntry? worldview = f.rt.worlds.worldview(f.worldId);
    expect(worldview, isNotNull);
    expect(worldview!.id, worldviewId);
    final List<LoreEntry> lore =
        f.rt.worlds.lore(f.worldId, onlyEnabled: true);
    expect(lore.map((LoreEntry e) => e.title), contains('世界观整体设定'));

    final Story story = f.rt.stories.byId(f.storyId)!;
    final World world = f.rt.worlds.byId(f.worldId)!;
    final CompiledPrompt prompt = const ContextCompiler().compile(CompileRequest(
      story: story,
      world: world,
      characters: const <Character>[],
      persona: f.rt.worlds.personas(f.worldId).first,
      state: StoryState.empty(),
      transcript: const <Message>[],
      playerInput: '我翻开账本。',
      lore: lore,
    ));
    final String system = prompt.messages.first.content;
    expect(system, contains('雾港由码头工会与港务局共同控制'));
    expect(system, contains('[世界观整体设定]'));
    final List<String> sources =
        prompt.trace.entries.map((TraceEntry e) => e.source).toList();
    expect(sources, contains('lore:世界观整体设定'));
    expect(sources, contains('lore:账本'));
    expect(prompt.trace.entries
            .firstWhere((TraceEntry e) => e.source == 'lore:世界观整体设定')
            .decision,
        BlockDecision.kept);
  });

  test('备份恢复保留世界观整体设定的特殊身份', () {
    final Directory temp = Directory.systemTemp.createTempSync('aster_worldview_');
    addTearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });
    final f = _fixture();
    addTearDown(() {
      f.rt.close();
      f.db.close();
    });
    f.rt.worlds.upsertLore(LoreEntry(
      id: WorldDao.worldviewId(f.worldId),
      worldId: f.worldId,
      title: '世界观整体设定',
      content: '只有港口与雨。',
      priority: 9,
      constant: true,
      position: kLorePosBeforeChar,
      selective: false,
    ));
    final StoryExport export = BackupService(f.rt).exportStory(f.storyId);
    final AppDatabase db2 = AppDatabase.inMemory();
    final AppRuntime rt2 = AppRuntime.fromDatabase(
      db2,
      clock: FixedClock(_t0),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      pluginRoot: p.join(temp.path, 'plugins'),
    );
    addTearDown(() {
      rt2.close();
      db2.close();
    });
    db2.write(() {
      BackupRestoreService(rt2).restoreStories(
        <Map<String, Object?>>[export.toJson()],
        imageDir: p.join(temp.path, 'images'),
      );
    });
    final Story restored = rt2.stories.recent(limit: 10).single;
    final LoreEntry? worldview = rt2.worlds.worldview(restored.worldId);
    expect(worldview, isNotNull, reason: '恢复后仍应能通过固定 id 找到总设定');
    expect(worldview!.content, '只有港口与雨。');
  });

  test('世界书导出导入保留世界观整体设定的扩展标记', () {
    final f = _fixture();
    addTearDown(() {
      f.rt.close();
      f.db.close();
    });
    final String sourceId = WorldDao.worldviewId(f.worldId);
    f.rt.worlds.upsertLore(LoreEntry(
      id: sourceId,
      worldId: f.worldId,
      title: '世界观整体设定',
      content: '海雾里有旧时代的钟声。',
      priority: 9,
      constant: true,
      position: kLorePosBeforeChar,
      selective: false,
    ));
    final LoreEntry entry = f.rt.worlds.worldview(f.worldId)!;
    final String json = exportWorldInfoJson(TavernWorldInfo(
      name: '雾港',
      entries: <TavernLoreEntry>[
        TavernLoreEntry(
          keys: entry.keys,
          secondaryKeys: entry.secondaryKeys,
          content: entry.content,
          name: entry.title,
          enabled: entry.enabled,
          constant: entry.constant,
          insertionOrder: entry.insertionOrder,
          priority: entry.priority,
          probability: entry.probability,
          position: entry.position,
          depth: entry.depth,
          recursive: entry.recursive,
          selective: entry.selective,
          selectiveLogic: entry.selectiveLogic,
          caseSensitive: entry.caseSensitive,
          matchWholeWords: entry.matchWholeWords,
          worldview: true,
        ),
      ],
    ));
    final TavernWorldInfo parsed = parseWorldInfoJson(json)!;
    expect(parsed.entries.single.worldview, isTrue);

    final String targetWorldId = f.rt.newId();
    f.rt.worlds.upsert(World(
      id: targetWorldId,
      title: '新世界',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: _t0,
      updatedAt: _t0,
    ));
    writeLoreEntries(f.rt, worldId: targetWorldId, entries: parsed.entries);
    final LoreEntry? imported = f.rt.worlds.worldview(targetWorldId);
    expect(imported, isNotNull, reason: '导入后仍应被识别为世界观总设定');
    expect(imported!.content, '海雾里有旧时代的钟声。');
  });

  test('无大纲叙事引导按回合分阶段，且有大纲时不注入', () {
    expect(buildOutlineFreeGuide(replyCount: 0), contains('开局'));
    expect(buildOutlineFreeGuide(replyCount: 5), contains('展开'));
    expect(buildOutlineFreeGuide(replyCount: 12), contains('深化'));
    expect(buildOutlineFreeGuide(replyCount: 30), contains('推进新章'));

    final f = _fixture();
    addTearDown(() {
      f.rt.close();
      f.db.close();
    });
    final Story story = f.rt.stories.byId(f.storyId)!;
    final World world = f.rt.worlds.byId(f.worldId)!;
    CompiledPrompt compile({String outline = '', int replies = 0}) =>
        const ContextCompiler().compile(CompileRequest(
          story: story,
          world: world,
          characters: const <Character>[],
          persona: f.rt.worlds.personas(f.worldId).first,
          state: StoryState.empty(),
          transcript: const <Message>[],
          playerInput: '我推开门。',
          outlineDigest: outline,
          storyReplyCount: replies,
        ));
    final String free = compile().messages.first.content;
    expect(free, contains('【无大纲叙事引导】'));
    expect(free, contains('开局'));
    expect(compile(replies: 12).messages.first.content, contains('深化'));

    final String outlined = compile(
      outline: '【故事大纲】共 2 个节点…\n→ 当前节点 [1] 开端',
    ).messages.first.content;
    expect(outlined, contains('【故事大纲】'));
    expect(outlined, isNot(contains('【无大纲叙事引导】')),
        reason: '已有大纲时不该再塞入无大纲引导，避免两套导演指令冲突');
  });

  testWidgets('状态栏渲染字段并可点按编辑', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final f = _fixture();
    addTearDown(() {
      f.rt.close();
      f.db.close();
    });
    final StoryState state = f.rt.states.latest(f.branchId)!;
    String? editedPath;
    Object? editedValue;
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[runtimeProvider.overrideWithValue(f.rt)],
        child: MaterialApp(
          home: Scaffold(
            body: StatusBarView(
              storyId: f.storyId,
              state: state,
              strings: AppStrings.zh,
              onEditValue: (String path, Object? value) {
                editedPath = path;
                editedValue = value;
              },
              onManage: () {},
            ),
          ),
        ),
      ),
    );
    expect(find.text('地点'), findsOneWidget);
    expect(find.text('港口档案室'), findsOneWidget);
    expect(find.text('暴雨'), findsOneWidget);

    await tester.tap(find.text('港口档案室'));
    await tester.pumpAndSettle();
    expect(find.text('编辑「地点」'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '码头栈桥');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(editedPath, 'scene.location');
    expect(editedValue, '码头栈桥');
    expect(tester.takeException(), isNull);
  });
}
