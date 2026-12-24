import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/narrative_segments.dart';
import 'package:aster_rp/core/domain/preset.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/core/text/regex_pipeline.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/play/play_page.dart';
import 'package:aster_rp/features/play/prompt_structure_sheet.dart';
import 'package:aster_rp/l10n/strings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

Future<AppRuntime> _makeRuntime(StorySettings settings) async {
  final AppDatabase db = AppDatabase.inMemory();
  final DateTime now = DateTime.utc(2026, 12, 24, 16);
  final AppRuntime rt = AppRuntime.fromDatabase(db, secrets: MemorySecretStore());
  rt.worlds.upsert(World(
      id: 'w1',
      title: '雨港',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: now,
      updatedAt: now));
  rt.worlds.upsertPersona(const Persona(id: 'p1', worldId: 'w1', name: '旅人', description: '玩家设定'));
  rt.worlds.upsertCharacter(const Character(id: 'c1', worldId: 'w1', name: '林合', importance: 5));
  rt.stories.create(
    Story(
        id: 's1',
        worldId: 'w1',
        title: 'M3 面板测试',
        personaId: 'p1',
        activeBranchId: 'b1',
        settings: settings,
        createdAt: now,
        updatedAt: now),
    Branch(id: 'b1', storyId: 's1', name: '主线', isMain: true, createdAt: now),
  );
  rt.states.insertSnapshot(
    id: 'snap0',
    storyId: 's1',
    branchId: 'b1',
    version: 0,
    seq: 0,
    state: StoryState.empty(),
    createdAt: now,
  );
  rt.providers.upsert(ProviderProfile(
    id: 'prov1',
    name: '本地假接口',
    kind: ProviderKind.openAiCompatible,
    baseUrl: 'http://127.0.0.1:1/v1',
    defaultModel: 'm',
    capabilities: const ProviderCapabilities(streaming: false),
    createdAt: now,
    updatedAt: now,
  ));
  rt.auth.setGrant(
      storyId: 's1', providerId: 'prov1', category: DataCategory.chat, allowed: true, at: now);
  return rt;
}

void main() {
  test('P-04.4 自定义 <status> 标签跨轮保留在模型历史，Aster 自有协议块被剥离', () async {
    final AppRuntime rt = await _makeRuntime(const StorySettings(
      promptMode: PromptMode.tavernCompat,
      allowModelStateWrites: false,
      stateWriteMode: StateWriteMode.off,
    ));
    addTearDown(() {
      rt.close();
    });
    rt.presets.upsert(Preset(
      id: 'sp',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      name: '基础预设',
      isDefault: true,
      promptOrder: const <String>['main', 'chatHistory'],
      blocks: const <PresetBlock>[
        PresetBlock(identifier: 'main', name: '主', content: 'MAIN_PROMPT'),
        PresetBlock(identifier: 'chatHistory', name: '史', marker: 'chatHistory'),
      ],
    ));
    final StorySession session = StorySession(rt, story: rt.stories.byId('s1')!)..load();
    await session.appendOpening('开场保留原文');
    // Insert an assistant history row containing custom status tag + Aster fence.
    final String dirty = '<status>hp: 10, mood: calm</status> 角色继续说话。\n```state\n{"ops":[]}\n```';
    expect(cleanNaturalProse(dirty), contains('<status>hp: 10, mood: calm</status>'));
    expect(cleanNaturalProse(dirty), isNot(contains('```state')));

    rt.db.db.execute(
      'INSERT INTO messages(id, story_id, branch_id, seq, role, kind, content, character_id, '
      'version, include_in_prompt, deleted, edited, segments, reasoning, meta, active_swipe_index, created_at) '
      "VALUES('m_custom_status', 's1', 'b1', 2, 'character', 'text', ?, 'c1', 1, 1, 0, 0, '[]', '', '{}', 0, ?)",
      <Object?>[dirty, DateTime.utc(2026, 12, 24).millisecondsSinceEpoch],
    );
    session.load();
    final prompt = session.preview('下一句');
    final String allSent = prompt.messages.map((m) => m.content).join('\n');
    expect(allSent, contains('<status>hp: 10, mood: calm</status>'),
        reason: '酒馆自定义状态标签默认保留给模型以维持跨轮记忆');
    expect(allSent, isNot(contains('"ops"')), reason: 'Aster 自有 state 协议块从历史剥离');

    // Display rule can hide custom tag on screen only.
    rt.regexes.upsert(RegexRule(
      id: 'hide_status',
      name: '隐藏状态标签',
      pattern: r'/<status>[\s\S]*?<\/status>/g',
      replacement: '',
      stage: RegexStage.display,
      placement: 'display',
      displayOnly: true,
    ));
    final String displayed = session.applyDisplayRegex(dirty);
    expect(displayed, isNot(contains('<status>')));
    expect(session.preview('下一句').messages.map((m) => m.content).join('\n'),
        contains('<status>hp: 10, mood: calm</status>'),
        reason: 'display 隐藏规则不影响模型上下文中的状态标签');
  });

  testWidgets('Prompt 面板未识别宏黄条逐个忽略，lore 概率未中行一键临时忽略概率', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 1900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AppRuntime rt = await _makeRuntime(const StorySettings(
      promptMode: PromptMode.tavernCompat,
      activePresetId: 'p_macro_lore',
      stateWriteMode: StateWriteMode.off,
    ));
    addTearDown(() => rt.close());
    rt.presets.upsert(Preset(
      id: 'p_macro_lore',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      name: '宏与词条预设',
      promptOrder: const <String>['main', 'chatHistory'],
      blocks: const <PresetBlock>[
        PresetBlock(
            identifier: 'main', name: '主提示', content: '正文 {{unknownMacroX:abc}} 与 {{char}}'),
        PresetBlock(identifier: 'chatHistory', name: '史', marker: 'chatHistory'),
      ],
    ));
    rt.worlds.upsertLore(LoreEntry(
      id: 'lore_p0',
      worldId: 'w1',
      title: '概率词条',
      content: 'LORE_PROB_ZERO_TEXT',
      keys: const <String>['雨'],
      probability: 0,
    ));
    final StorySession session = StorySession(rt, story: rt.stories.byId('s1')!)..load();

    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          runtimeProvider.overrideWithValue(rt),
          stringsProvider.overrideWithValue(AppStrings.zh),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: PromptStructureSheet(
              storyId: 's1',
              session: session,
              initialDraft: '窗外下雨',
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.textContaining('未识别宏警告'), findsWidgets);
    expect(find.textContaining('{{unknownMacroX:abc}}'), findsWidgets);

    // Click the per-token ignore chip in the macro warning card.
    final Finder ignoreChip = find.widgetWithText(ActionChip, '忽略提示: {{unknownMacroX:abc}}');
    expect(ignoreChip, findsOneWidget);
    await tester.ensureVisible(ignoreChip);
    await tester.tap(ignoreChip);
    await tester.pump();
    expect(find.textContaining('未识别宏警告'), findsNothing, reason: '点击一键忽略后未知宏提示卡片消失');

    // Lore probability miss row has inline temporary bypass button.
    final Finder bypassBtn = find.text('下次忽略概率试注');
    expect(bypassBtn, findsOneWidget);
    await tester.ensureVisible(bypassBtn);
    await tester.tap(bypassBtn);
    await tester.pump();

    expect(session.temporaryIgnoreLoreProbabilityIds, contains('lore_p0'));
    expect(rt.worlds.lore('w1').single.probability, 0, reason: '临时忽略概率只改内存，不改世界书条目概率');
    expect(find.text('恢复概率判定'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('PlayPage 气泡模式 display 正则只改屏幕文字，不改 DB 也不进模型历史', (WidgetTester tester) async {
    final AppRuntime rt = await _makeRuntime(const StorySettings(
      scrollAvg: false,
      promptMode: PromptMode.tavernCompat,
      stateWriteMode: StateWriteMode.off,
      allowModelStateWrites: false,
    ));
    addTearDown(() => rt.close());
    rt.presets.upsert(Preset(
      id: 'pp',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      name: '基础',
      isDefault: true,
      promptOrder: const <String>['main', 'chatHistory'],
      blocks: const <PresetBlock>[
        PresetBlock(identifier: 'main', name: '主', content: 'MAIN'),
        PresetBlock(identifier: 'chatHistory', name: '史', marker: 'chatHistory'),
      ],
    ));
    rt.regexes.upsert(RegexRule(
      id: 'ui_only',
      name: '气泡隐藏词',
      pattern: 'SECRET_WORD_FOR_SCREEN',
      replacement: '屏幕替换词',
      stage: RegexStage.display,
      placement: 'display',
      displayOnly: true,
    ));
    final StorySession session = StorySession(rt, story: rt.stories.byId('s1')!)..load();
    await session.appendOpening('角色说了一句 SECRET_WORD_FOR_SCREEN 结尾');

    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          runtimeProvider.overrideWithValue(rt),
          stringsProvider.overrideWithValue(AppStrings.zh),
        ],
        child: const MaterialApp(home: PlayPage(storyId: 's1')),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 200));

    expect(
      find.byWidgetPredicate(
          (Widget w) => w is SelectableText && (w.data?.contains('屏幕替换词') ?? false)),
      findsWidgets,
      reason: '气泡界面渲染的是 display 正则后的文本',
    );
    final String dbContent = session.recent(limit: 10).last.content;
    expect(dbContent, contains('SECRET_WORD_FOR_SCREEN'));
    expect(dbContent, isNot(contains('屏幕替换词')));
    expect(session.preview('下一轮输入').messages.map((m) => m.content).join('\n'),
        isNot(contains('屏幕替换词')),
        reason: '模型历史读取原始 content，不含 display 正则结果');
    expect(tester.takeException(), isNull);
  });
}
