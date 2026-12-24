import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/domain/preset.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/play/prompt_structure_sheet.dart';
import 'package:aster_rp/l10n/strings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Prompt 结构面板本地零网络预览、缺 marker 黄条、临时禁块不写预设并同步会话', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 1800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AppDatabase db = AppDatabase.inMemory();
    final DateTime now = DateTime.utc(2026, 12, 24, 12);
    final AppRuntime rt = AppRuntime.fromDatabase(db, secrets: MemorySecretStore());
    addTearDown(() {
      rt.close();
      db.close();
    });
    rt.worlds.upsert(World(
      id: 'w1',
      title: '雨港',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: now,
      updatedAt: now,
    ));
    rt.worlds
        .upsertPersona(const Persona(id: 'p1', worldId: 'w1', name: '旅人', description: '路人身份'));
    rt.worlds.upsertCharacter(Character(
      id: 'c1',
      worldId: 'w1',
      name: '林合',
      importance: 5,
      extra: const <String, Object?>{'cardDescription': '林合角色描述CARD_DESC_WIDGET'},
    ));
    rt.stories.create(
      Story(
        id: 's1',
        worldId: 'w1',
        title: '测试故事',
        personaId: 'p1',
        activeBranchId: 'b1',
        settings: const StorySettings(
          promptMode: PromptMode.tavernCompat,
          activePresetId: 'preset_widget',
          stateWriteMode: StateWriteMode.off,
        ),
        createdAt: now,
        updatedAt: now,
      ),
      Branch(id: 'b1', storyId: 's1', name: '主线', isMain: true, createdAt: now),
    );
    rt.providers.upsert(ProviderProfile(
      id: 'prov1',
      name: '本地假接口',
      kind: ProviderKind.openAiCompatible,
      baseUrl: 'http://127.0.0.1:1/v1',
      defaultModel: 'panel-model',
      capabilities: const ProviderCapabilities(streaming: false),
      createdAt: now,
      updatedAt: now,
    ));
    rt.auth.setGrant(
      storyId: 's1',
      providerId: 'prov1',
      category: DataCategory.chat,
      allowed: true,
      at: now,
    );
    const String longMain = '主提示完整展开文本_WIDGET_FULL_EXPAND_$longSuffix';
    rt.presets.upsert(Preset(
      id: 'preset_widget',
      name: '面板预设',
      createdAt: now,
      updatedAt: now,
      promptOrder: <String>['main', 'tone', 'chatHistory', 'jailbreak'],
      blocks: <PresetBlock>[
        PresetBlock(identifier: 'main', name: '主提示', content: longMain),
        PresetBlock(identifier: 'tone', name: '语气开关块', content: '语气开关块正文_TONE_WIDGET'),
        PresetBlock(identifier: 'chatHistory', name: '历史', marker: 'chatHistory'),
        PresetBlock(
          identifier: 'jailbreak',
          name: '尾后指令',
          content: '尾后指令正文_JAIL_WIDGET',
          role: 'user',
        ),
      ],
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
              initialDraft: '草稿D',
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.textContaining('预设缺少 worldInfoBefore marker'), findsWidgets);
    expect(find.text('语气开关块'), findsOneWidget);
    expect(find.text('尾后指令'), findsOneWidget);

    final int auditCountBefore = db.scalarInt('SELECT COUNT(*) FROM outbound_audit');
    final int messagesBefore = db.scalarInt('SELECT COUNT(*) FROM messages');

    // Toggle temporary disable on `tone`.
    final Finder toneSwitch = find.byKey(const Key('promptDisableSwitch-tone'));
    expect(toneSwitch, findsOneWidget);
    await tester.tap(toneSwitch);
    await tester.pump();

    expect(session.temporaryDisabledPresetIds, contains('tone'));
    expect(
        rt.presets
            .byId('preset_widget')!
            .blocks
            .firstWhere((PresetBlock b) => b.identifier == 'tone')
            .enabled,
        isTrue);
    expect(db.scalarInt('SELECT COUNT(*) FROM outbound_audit'), auditCountBefore);
    expect(db.scalarInt('SELECT COUNT(*) FROM messages'), messagesBefore);
    expect(find.textContaining('已临时禁用 1 块'), findsOneWidget);

    // Expand main row to view complete text.
    await tester.tap(find.text('主提示'));
    await tester.pump();
    expect(
      find.byWidgetPredicate((Widget w) =>
          w is SelectableText &&
          ((w.data?.contains(longMain) ?? false) ||
              (w.textSpan?.toPlainText().contains(longMain) ?? false))),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    // Restore all temporary disables.
    await tester.tap(find.text('全部恢复'));
    await tester.pump();
    expect(session.temporaryDisabledPresetIds, isEmpty);

    // Open redacted HTTP body preview page.
    final Finder previewBtn = find.widgetWithText(FilledButton, '预览发送体（JSON）');
    await tester.ensureVisible(previewBtn.first);
    await tester.tap(previewBtn.first);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('promptWireBodyJsonText')), findsOneWidget);
    final SelectableText jsonWidget =
        tester.widget<SelectableText>(find.byKey(const Key('promptWireBodyJsonText')));
    expect(jsonWidget.data, contains('panel-model'));
    expect(jsonWidget.data, isNot(contains('PANEL_SECRET_API_KEY')));
    expect(tester.takeException(), isNull);
  });
}

const String longSuffix = '雨夜长句用于确认展开不被省略号截断。' '0123456789' '0123456789';
