import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/domain/preset.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/preset_bridge.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/import/preset_editor_page.dart';
import 'package:aster_rp/l10n/strings.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final DateTime _t0 = DateTime.utc(2026, 12, 24, 12);

Preset _makePreset(
  String id, {
  String? storyId,
  String? name,
  bool enabled = true,
  bool isDefault = false,
  List<PresetBlock> blocks = const <PresetBlock>[
    PresetBlock(identifier: 'main', name: 'Main', content: 'body'),
  ],
  List<String> promptOrder = const <String>['main'],
  Map<String, Object?> samplingJson = const <String, Object?>{},
}) =>
    Preset(
      id: id,
      storyId: storyId,
      name: name ?? id,
      blocks: blocks,
      promptOrder: promptOrder,
      samplingJson: samplingJson,
      enabled: enabled,
      isDefault: isDefault,
      createdAt: _t0,
      updatedAt: _t0,
    );

Future<AppRuntime> _buildRuntime(String storyId) async {
  final AppDatabase db = AppDatabase.inMemory();
  int seq = 0;
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    secrets: MemorySecretStore(),
    newId: () => 'generated_${++seq}',
  );
  const String worldId = 'world-1';
  rt.worlds.upsert(World(
    id: worldId,
    title: 'World',
    premise: '',
    setting: '',
    rules: '',
    tone: '',
    createdAt: _t0,
    updatedAt: _t0,
  ));
  rt.worlds.upsertPersona(const Persona(id: 'persona-1', worldId: worldId, name: 'Reader'));
  const String branchId = 'branch-1';
  rt.stories.create(
    Story(
      id: storyId,
      worldId: worldId,
      title: 'Story',
      personaId: 'persona-1',
      activeBranchId: branchId,
      settings: const StorySettings(temperature: 0.77),
      createdAt: _t0,
      updatedAt: _t0,
    ),
    Branch(
      id: branchId,
      storyId: storyId,
      name: 'Main',
      isMain: true,
      createdAt: _t0,
    ),
  );
  return rt;
}

Widget _wrap(AppRuntime rt, Widget child) {
  return ProviderScope(
    overrides: <Override>[
      runtimeProvider.overrideWithValue(rt),
      stringsProvider.overrideWithValue(AppStrings.zh),
    ],
    child: MaterialApp(
      theme: ThemeData(useMaterial3: true, brightness: Brightness.dark),
      home: child,
    ),
  );
}

void main() {
  testWidgets('story list badges and explicit use/cancel write StorySettings.activePresetId',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const String storyId = 'story-ui';
    final AppRuntime rt = await _buildRuntime(storyId);
    addTearDown(rt.close);

    rt.presets
        .upsert(_makePreset('sDef', storyId: storyId, name: 'Story Default', isDefault: true));
    rt.presets.upsert(_makePreset('gDef', name: 'Global Default', isDefault: true));
    rt.presets.upsert(_makePreset(
      'sPick',
      storyId: storyId,
      name: 'Explicit Pick',
      enabled: false,
      isDefault: false,
    ));

    await tester.pumpWidget(_wrap(rt, const PresetEditorPage(storyId: storyId)));
    await tester.pumpAndSettle();

    final Finder sDefCard = find.byKey(const ValueKey<String>('preset-card-sDef'));
    final Finder sPickCard = find.byKey(const ValueKey<String>('preset-card-sPick'));
    final Finder gDefCard = find.byKey(const ValueKey<String>('preset-card-gDef'));

    expect(
      find.descendant(of: sDefCard, matching: find.text('当前故事生效中')),
      findsOneWidget,
    );
    expect(find.descendant(of: gDefCard, matching: find.text('全局默认')), findsOneWidget);
    expect(
      find.descendant(of: sPickCard, matching: find.text('已停用')),
      findsOneWidget,
    );
    expect(find.textContaining('只读预览'), findsNothing);
    expect(
      find.descendant(of: sDefCard, matching: find.text('已启用（候选中）')),
      findsNothing,
      reason: 'effective story default is active, not merely a candidate',
    );

    final Size buttonSize = tester.getSize(
      find.descendant(
          of: sPickCard, matching: find.byKey(const ValueKey<String>('preset-use-sPick'))),
    );
    expect(buttonSize.height, greaterThanOrEqualTo(44));
    expect(buttonSize.width, greaterThanOrEqualTo(44));

    // Use button explicitly selects even though preset.enabled is false.
    await tester.tap(find.byKey(const ValueKey<String>('preset-use-sPick')));
    await tester.pumpAndSettle();
    expect(rt.stories.byId(storyId)!.settings.activePresetId, 'sPick');
    expect(rt.presets.byId('sPick')!.enabled, isFalse);
    expect(
      find.descendant(of: sPickCard, matching: find.text('当前故事生效中')),
      findsOneWidget,
    );
    expect(find.text('取消当前故事使用'), findsWidgets);

    // Candidate enabled Switch only toggles candidate eligibility, not activePresetId.
    final Finder pickSwitch = find.descendant(of: sPickCard, matching: find.byType(Switch));
    await tester.ensureVisible(pickSwitch);
    await tester.tap(pickSwitch);
    await tester.pumpAndSettle();
    expect(rt.presets.byId('sPick')!.enabled, isTrue);
    expect(rt.stories.byId(storyId)!.settings.activePresetId, 'sPick');

    // Cancel clears explicit activePresetId; default fallback becomes visible again.
    await tester.tap(find.byKey(const ValueKey<String>('preset-use-sPick')));
    await tester.pumpAndSettle();
    expect(rt.stories.byId(storyId)!.settings.activePresetId, isNull);
    expect(rt.stories.byId(storyId)!.settings.temperature, 0.77,
        reason: 'updating activePresetId preserves unrelated StorySettings fields');
    expect(
      find.descendant(of: sDefCard, matching: find.text('当前故事生效中')),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('import into story auto-selects it over global default and preserves export data',
      (WidgetTester tester) async {
    final AppRuntime rt = await _buildRuntime('story-import');
    addTearDown(rt.close);
    rt.presets.upsert(_makePreset('globalDef', isDefault: true));

    final Preset imported = importTavernPresetIntoRuntime(
      rt,
      '''{
        "name": "Imported Story Preset",
        "prompts": [{"identifier":"main","name":"M","content":"hello"}],
        "prompt_order": [
          {"character_id": 100001, "order": [{"identifier":"main","enabled":true}]},
          {"character_id": 100002, "order": [{"identifier":"main","enabled":false}]}
        ],
        "prefill": "PF",
        "temperature": 0.66,
        "custom_top_field": "keep-import"
      }''',
      storyId: 'story-import',
      fileName: 'imported.json',
    );

    expect(imported.storyId, 'story-import');
    expect(imported.promptOrderGroups, hasLength(2));
    expect(rt.stories.byId('story-import')!.settings.activePresetId, imported.id);
    expect(rt.presets.defaultFor('story-import')!.id, imported.id);
    expect(rt.presets.defaultFor('another-story')!.id, 'globalDef',
        reason: 'story import does not become another story global default');

    final String exported = exportPresetToTavernJson(rt.presets.byId(imported.id)!);
    expect(exported, contains('keep-import'));
    expect(exported, contains('"temperature": 0.66'));

    // Story sampling application from detail page writes StorySettings + source.
    tester.view.physicalSize = const Size(1100, 2200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _wrap(
        rt,
        PresetDetailPage(
          preset: rt.presets.byId(imported.id)!,
          storyId: 'story-import',
        ),
      ),
    );
    await tester.pumpAndSettle();
    final Finder applyButton = find.text('应用到当前故事采样');
    await tester.ensureVisible(applyButton);
    await tester.tap(applyButton);
    await tester.pumpAndSettle();
    final StorySettings settings = rt.stories.byId('story-import')!.settings;
    expect(settings.temperature, closeTo(0.66, 1e-9));
    expect(settings.samplingSourceLabel, 'preset:${imported.id}:Imported Story Preset');
    expect(find.textContaining('来自预设：Imported Story Preset'), findsWidgets);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('detail editor validates identifier conflict, syncs rename/order and adds block',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final AppRuntime rt = await _buildRuntime('story-detail');
    addTearDown(rt.close);

    final Preset initial = Preset(
      id: 'detail-preset',
      name: 'Detail Preset',
      blocks: const <PresetBlock>[
        PresetBlock(identifier: 'tone', name: 'ToneBlock', content: 'tone body'),
        PresetBlock(identifier: 'main', name: 'MainBlock', content: 'main body'),
        PresetBlock(identifier: 'chatHistory', name: 'HistoryMarker', marker: 'chatHistory'),
        PresetBlock(
          identifier: 'spare',
          name: 'SpareStoredBlock',
          content: 'stored only',
          rawExtensions: <String, Object?>{'custom_block_key': 'keep-spare'},
        ),
      ],
      promptOrder: const <String>['main', 'tone', 'chatHistory'],
      createdAt: _t0,
      updatedAt: _t0,
    );
    rt.presets.upsert(initial);

    await tester.pumpWidget(
      _wrap(
        rt,
        Builder(
          builder: (BuildContext context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () {
                  Navigator.of(context).push<bool>(
                    MaterialPageRoute<bool>(
                      builder: (BuildContext context) => PresetDetailPage(
                        preset: initial,
                        storyId: 'story-detail',
                      ),
                    ),
                  );
                },
                child: const Text('open-detail'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open-detail'));
    await tester.pumpAndSettle();

    expect(find.byType(ReorderableListView), findsOneWidget);
    expect(find.text('未列入 prompt_order（仅存储，不注入）'), findsOneWidget);
    expect(find.textContaining('SpareStoredBlock'), findsOneWidget);

    // Edit first prompt_order block (`main`, despite blocks starting with `tone`).
    await tester.tap(find.text('MainBlock'));
    await tester.pumpAndSettle();

    final Finder identifierField = find.byKey(const ValueKey<String>('block-identifier-field'));
    await tester.enterText(identifierField, 'tone');
    await tester.tap(find.byKey(const ValueKey<String>('block-save-button')));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('block-identifier-error')), findsOneWidget);
    expect(identifierField, findsOneWidget, reason: 'conflicting identifier keeps dialog open');

    await tester.enterText(identifierField, 'renamed_main');
    await tester.enterText(
      find.byKey(const ValueKey<String>('block-content-field')),
      'Edited body ',
    );
    await tester.tap(find.text('{{user}}'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey<String>('block-save-button')));
    await tester.pumpAndSettle();

    // Append a brand-new block via the dialog.
    final Finder newBlockButton = find.byKey(const ValueKey<String>('preset-new-block-button'));
    await tester.ensureVisible(newBlockButton);
    await tester.tap(newBlockButton);
    await tester.pumpAndSettle();
    await tester.enterText(identifierField, 'extra_block');
    await tester.enterText(
      find.byKey(const ValueKey<String>('block-content-field')),
      'New block body',
    );
    await tester.tap(find.byKey(const ValueKey<String>('block-save-button')));
    await tester.pumpAndSettle();
    expect(find.textContaining('extra_block'), findsWidgets);

    final Finder savePreset = find.byKey(const ValueKey<String>('preset-save-bottom'));
    await tester.ensureVisible(savePreset);
    await tester.tap(savePreset);
    await tester.pumpAndSettle();

    final Preset saved = rt.presets.byId(initial.id)!;
    expect(saved.blocks.map((PresetBlock b) => b.identifier),
        containsAll(<String>['renamed_main', 'tone', 'chatHistory', 'spare', 'extra_block']));
    expect(saved.blocks.any((PresetBlock b) => b.identifier == 'main'), isFalse);
    expect(saved.promptOrder, <String>['renamed_main', 'tone', 'chatHistory', 'extra_block']);
    expect(saved.promptOrder, isNot(contains('spare')));
    expect(saved.blocks.firstWhere((b) => b.identifier == 'renamed_main').content,
        'Edited body {{user}}');
    expect(
        saved.blocks.firstWhere((b) => b.identifier == 'spare').rawExtensions['custom_block_key'],
        'keep-spare');
    expect(find.text('open-detail'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('narrow phone layout renders list, detail, dialogs without overflow',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final AppRuntime rt = await _buildRuntime('story-narrow');
    addTearDown(rt.close);
    final Preset narrowPreset = _makePreset(
      'narrow-preset',
      storyId: 'story-narrow',
      name: 'A fairly long preset name for narrow screen wrapping',
      isDefault: true,
      blocks: const <PresetBlock>[
        PresetBlock(identifier: 'main', name: 'Main', content: 'Body'),
        PresetBlock(identifier: 'spare-long-identifier', name: 'Spare', content: 'Stored'),
      ],
      promptOrder: const <String>['main'],
      samplingJson: const <String, Object?>{'temperature': 0.7},
    ).copyWith(prefill: '{{char}} prefill', authorsNote: 'note');
    rt.presets.upsert(narrowPreset);

    await tester.pumpWidget(_wrap(rt, const PresetEditorPage(storyId: 'story-narrow')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // Re-open detail with prefill and authors note set so those lines lay out too.
    await tester.pumpWidget(_wrap(
      rt,
      PresetDetailPage(
        preset: narrowPreset,
        storyId: 'story-narrow',
      ),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final Finder newBlock = find.byKey(const ValueKey<String>('preset-new-block-button'));
    await tester.ensureVisible(newBlock);
    await tester.tap(newBlock);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    Navigator.of(tester.element(find.byType(AlertDialog))).pop();
    await tester.pumpAndSettle();

    final Finder insertMarker = find.text('插入 marker 占位块').first;
    await tester.ensureVisible(insertMarker);
    await tester.tap(insertMarker);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('chatHistory'), findsWidgets);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  test('pure reorder, unlisted append/remove and identifier helpers', () {
    PresetBlock b(String id) => PresetBlock(identifier: id, name: id);
    final Preset preset = Preset(
      id: 'pure',
      name: 'pure',
      blocks: <PresetBlock>[b('b'), b('a'), b('c'), b('d')],
      promptOrder: const <String>['a', 'b', 'c'],
      createdAt: _t0,
      updatedAt: _t0,
    );
    final Preset reordered = reorderPresetBlocks(preset, 0, 3);
    expect(reordered.promptOrder, <String>['b', 'c', 'a']);
    expect(orderedListedBlocks(reordered).map((PresetBlock e) => e.identifier),
        <String>['b', 'c', 'a']);
    final Preset removed = removeBlockFromPromptOrder(reordered, 'b');
    expect(unlistedBlocksOf(removed).map((PresetBlock e) => e.identifier),
        containsAll(<String>['b', 'd']));
    final Preset appended = appendBlockToPromptOrder(removed, 'd');
    expect(appended.promptOrder, contains('d'));
    expect(isPresetBlockIdentifierAvailable(preset, 'a'), isFalse);
    expect(isPresetBlockIdentifierAvailable(preset, 'fresh'), isTrue);
  });
}
