import 'dart:io';

import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/tavern/character_card.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/import/card_preview_sheet.dart';
import 'package:aster_rp/features/import/import_wizard_page.dart';
import 'package:aster_rp/l10n/strings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('导入预览默认绑定现有 Persona 且不写角色描述，creator_notes 默认不注入，世界 setting 不被覆盖',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 1800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AppDatabase db = AppDatabase.inMemory();
    final DateTime now = DateTime.utc(2026, 12, 24, 15);
    final AppRuntime rt = AppRuntime.fromDatabase(db, secrets: MemorySecretStore());
    addTearDown(() {
      rt.close();
      db.close();
    });
    rt.worlds.upsert(World(
      id: 'w_old',
      title: '已有世界',
      premise: '',
      setting: '原世界设定绝不覆盖_ORIGINAL_SETTING',
      rules: '',
      tone: '',
      createdAt: now,
      updatedAt: now,
    ));
    rt.worlds.upsertPersona(Persona(
      id: 'persona_existing',
      worldId: 'w_old',
      name: '既有旅人',
      description: '用户原本写的玩家身份描述_EXISTING_PERSONA',
    ));

    final CharacterCard card = parseCharacterCardJson(
      File('test/fixtures/tavern_card_full_v3.json').readAsStringSync(),
    )!;
    final ImportedCard item = ImportedCard(fileName: 'card_full.json', card: card);

    CardImportDecision? capturedDecision;
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          runtimeProvider.overrideWithValue(rt),
          stringsProvider.overrideWithValue(AppStrings.zh),
        ],
        child: MaterialApp(
          home: Builder(
            builder: (BuildContext context) => FilledButton(
              onPressed: () async {
                capturedDecision = await showCardPreviewSheet(
                  context,
                  item: item,
                  worlds: rt.worlds.list(limit: 50),
                  preferredWorldId: 'w_old',
                );
              },
              child: const Text('open preview'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open preview'));
    await tester.pumpAndSettle();

    // Field mapping preview is visible; creator_notes injection checkbox is off.
    expect(find.textContaining('字段映射预览'), findsOneWidget);
    final Finder checkboxWithHint = find.ancestor(
      of: find.text('将作者说明 (creator_notes) 作为提示注入'),
      matching: find.byType(CheckboxListTile),
    );
    expect(checkboxWithHint, findsOneWidget);
    final CheckboxListTile cnTile = tester.widget<CheckboxListTile>(checkboxWithHint.first);
    expect(cnTile.value, isFalse);

    // Tap the sheet's primary confirm button (last FilledButton on screen).
    final Finder filledBtns = find.byType(FilledButton);
    await tester.ensureVisible(filledBtns.last);
    await tester.pumpAndSettle();
    await tester.tap(filledBtns.last);
    await tester.pumpAndSettle();
    expect(capturedDecision, isNotNull);
    expect(capturedDecision!.existingPersonaId, 'persona_existing', reason: '默认选中已有世界里的现有 Persona');
    expect(capturedDecision!.injectCreatorNotes, isFalse);
    expect(capturedDecision!.writeScenarioToWorldSetting, isFalse);

    // Open the real wizard page and execute its exact write path.
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          runtimeProvider.overrideWithValue(rt),
          stringsProvider.overrideWithValue(AppStrings.zh),
        ],
        child: const MaterialApp(home: ImportWizardPage(worldId: 'w_old')),
      ),
    );
    await tester.pump();

    final dynamic wizardState = tester.state(find.byType(ImportWizardPage));
    await (wizardState.applyImportForTesting(item, capturedDecision!) as Future);
    await tester.pump();

    final World? w = rt.worlds.byId('w_old');
    expect(w?.setting, '原世界设定绝不覆盖_ORIGINAL_SETTING', reason: '挂到现有世界默认绝不把角色 scenario 写进世界 setting');

    // Persona binding: existing-world story creation is not triggered, and the
    // existing persona was NOT overwritten with card.description.
    final Persona? p = rt.worlds.personaById('persona_existing');
    expect(p?.description, '用户原本写的玩家身份描述_EXISTING_PERSONA');
    expect(p?.description, isNot(contains('CARD_DESCRIPTION_FULL_FIELD')));

    final List<Character> chars = rt.worlds.characters('w_old');
    final Character imported = chars.firstWhere((Character c) => c.name == card.name);
    expect(imported.cardPersonality, contains('PERSONALITY_TOKEN_101'));
    expect(imported.speechStyle, isEmpty, reason: '新导入不再把 personality 截断写进 speechStyle');
    expect(imported.background, isEmpty, reason: '新导入不再把 creator_notes 写进 background');
    expect(imported.creatorNotesText, contains('CREATOR_NOTE_SECRET_202'));
    expect(imported.injectCreatorNotes, isFalse);
    expect(imported.mesExampleRaw, contains('<START>'));
    expect(imported.mesExampleRaw, contains('MES_EXAMPLE_BLOCK_THREE'));
    expect(imported.cardJson, isNotEmpty);
    expect(imported.cardJson.toString(), contains('CUSTOM_KEEP_ME_TOKEN_606'));
    expect(imported.allAlternateGreetings, hasLength(3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('新建世界导入创建干净 Persona、故事绑定 primaryCharacterId 与备选开场白', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AppDatabase db = AppDatabase.inMemory();
    final AppRuntime rt = AppRuntime.fromDatabase(db, secrets: MemorySecretStore());
    addTearDown(() {
      rt.close();
      db.close();
    });
    final CharacterCard card = parseCharacterCardJson(
      File('test/fixtures/tavern_card_full_v3.json').readAsStringSync(),
    )!;
    final ImportedCard item = ImportedCard(fileName: 'card_new.json', card: card);

    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          runtimeProvider.overrideWithValue(rt),
          stringsProvider.overrideWithValue(AppStrings.zh),
        ],
        child: const MaterialApp(home: ImportWizardPage()),
      ),
    );
    await tester.pump();
    final dynamic wizardState = tester.state(find.byType(ImportWizardPage));

    const CardImportDecision decision = CardImportDecision(
      useAlternateGreetings: true,
      worldId: null,
      existingPersonaId: null,
      newPersonaName: '我',
      newPersonaDescription: '',
      cardSystemPromptMode: 'mergeWithMain',
    );
    await (wizardState.applyImportForTesting(item, decision) as Future);

    final List<Story> stories = rt.stories.recent(limit: 10);
    expect(stories, hasLength(1));
    final Story story = stories.single;
    expect(story.settings.promptMode, PromptMode.tavernCompat);
    expect(story.settings.primaryCharacterId, isNotNull);
    expect(story.settings.cardSystemPromptMode, 'mergeWithMain');
    expect(story.settings.greetings.length, greaterThanOrEqualTo(4),
        reason: '首条开场 + 3 条备选全部进入可选 greetings');
    expect(story.settings.greetings, contains('备选开场三：桌上的茶已经凉了，他推过一只干净杯子。'));

    final Persona? p = rt.worlds.personaById(story.personaId);
    expect(p?.description, isEmpty, reason: '新建 Persona 默认描述为空模板，绝不复制角色 description');
    expect(p?.name, '我');

    final World? w = rt.worlds.byId(story.worldId);
    expect(w?.setting, isEmpty, reason: '默认不将角色 scenario 写入世界 setting');
    final Character c = rt.worlds.characters(story.worldId).single;
    expect(story.settings.primaryCharacterId, c.id);
    expect(tester.takeException(), isNull);
  });
}
