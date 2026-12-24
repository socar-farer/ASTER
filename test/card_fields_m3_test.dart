import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/tavern/character_card.dart';
import 'package:aster_rp/core/tavern/character_card_export.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/home/character_card_page.dart';
import 'package:aster_rp/l10n/strings.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final DateTime _now = DateTime.utc(2026, 12, 24, 10);

World _world() => World(
      id: 'world-1',
      title: '雾港',
      premise: '雨港谜案',
      setting: '1927 年雾港世界设定，绝不能塞进空 scenario',
      rules: '',
      tone: '',
      createdAt: _now,
      updatedAt: _now,
    );

Map<String, Object?> _dataOf(Map<String, Object?> map) => map['data'] is Map
    ? (map['data']! as Map).map((Object? k, Object? v) => MapEntry(k.toString(), v))
    : map;

void main() {
  group('Character 酒馆一等字段 getters', () {
    test('优先 extra 独立键，保留 mes_example 原格式，personality 绝不回退 speechStyle', () {
      const String mes = '<START>\n{{char}}: 你迟到了。\n{{user}}: 雨太大了。\n<START>\n{{char}}: 把伞留下。';
      final Character c = Character(
        id: 'c1',
        worldId: 'world-1',
        name: '林合',
        persona: 'persona 列描述',
        speechStyle: '被污染的说话风格：慢条斯理前 240 字…',
        extra: const <String, Object?>{
          'cardDescription': '完整角色描述全文',
          'cardPersonality': '完整性格全文：外冷内热，固执而敏锐',
          'scenario': '雾港旧码头，暴雨',
          'messageExample': mes,
          'systemPrompt': '系统提示全文',
          'postHistoryInstructions': '历史后指令全文',
          'creatorNotes': '作者说明全文',
          'depthPrompt': <String, Object?>{
            'prompt': '深度提示全文',
            'depth': 4,
            'role': 'assistant',
          },
          'alternateGreetings': <Object?>['备选开场一', '备选开场二'],
          'cardRaw': <String, Object?>{
            'description': 'raw 里的描述（不应盖过 extra）',
            'personality': 'raw 里的性格',
          },
        },
      );

      expect(c.cardDescription, '完整角色描述全文');
      expect(c.cardPersonality, '完整性格全文：外冷内热，固执而敏锐');
      expect(c.cardScenario, '雾港旧码头，暴雨');
      expect(c.mesExampleRaw, mes);
      expect(c.mesExampleRaw, contains('<START>'));
      expect(c.mesExampleRaw, contains('{{char}}:'));
      expect(c.mesExampleRaw, contains('\n'));
      expect(c.cardSystemPrompt, '系统提示全文');
      expect(c.postHistoryInstructions, '历史后指令全文');
      expect(c.creatorNotesText, '作者说明全文');
      expect(c.depthPromptText, '深度提示全文');
      expect(c.depthPromptDepth, 4);
      expect(c.depthPromptRole, 'assistant');
      expect(c.injectCreatorNotes, isFalse, reason: '作者说明默认绝不注入');
      expect(c.allAlternateGreetings, <String>['备选开场一', '备选开场二']);

      final Character polluted = c.copyWith(
        speechStyle: '只有说话风格补充',
        extra: const <String, Object?>{},
        cardJson: const <String, Object?>{},
      );
      expect(polluted.cardPersonality, '', reason: 'personality 不能拿 speechStyle 顶替');
      expect(polluted.cardDescription, 'persona 列描述');
      expect(polluted.cardScenario, '');
      expect(polluted.mesExampleRaw, '');

      final Character injected =
          c.copyWith(extra: <String, Object?>{...c.extra, 'injectCreatorNotes': true});
      expect(injected.injectCreatorNotes, isTrue);

      final Character depthString = Character(
        id: 'c2',
        worldId: 'world-1',
        name: 'D',
        extra: const <String, Object?>{
          'depthPrompt': '纯字符串 depth prompt',
        },
      );
      expect(depthString.depthPromptText, '纯字符串 depth prompt');
      expect(depthString.depthPromptDepth, isNull);
      expect(depthString.depthPromptRole, isNull);
    });

    test('兼容 cardRaw 完整 V2 包装与裸 data map，以及 cardJson 兜底', () {
      final Character wrapped = Character(
        id: 'c3',
        worldId: 'world-1',
        name: 'W',
        persona: 'persona 兜底描述',
        cardJson: const <String, Object?>{
          'description': 'cardJson 描述',
          'personality': 'cardJson 性格',
        },
        extra: const <String, Object?>{
          'cardRaw': <String, Object?>{
            'spec': 'chara_card_v2',
            'spec_version': '2.0',
            'data': <String, Object?>{
              'description': 'cardRaw 包装描述',
              'personality': 'cardRaw 包装性格',
              'scenario': 'cardRaw 包装场景',
              'mes_example': '<START>\n{{char}}: raw 原句',
              'system_prompt': 'cardRaw 系统提示',
              'post_history_instructions': 'cardRaw 后指令',
              'creator_notes': 'cardRaw 作者注释',
              'alternate_greetings': <String>['raw 备选'],
            },
          },
        },
      );
      expect(wrapped.cardDescription, 'cardRaw 包装描述');
      expect(wrapped.cardPersonality, 'cardRaw 包装性格');
      expect(wrapped.cardScenario, 'cardRaw 包装场景');
      expect(wrapped.mesExampleRaw, '<START>\n{{char}}: raw 原句');
      expect(wrapped.cardSystemPrompt, 'cardRaw 系统提示');
      expect(wrapped.postHistoryInstructions, 'cardRaw 后指令');
      expect(wrapped.creatorNotesText, 'cardRaw 作者注释');
      expect(wrapped.allAlternateGreetings, <String>['raw 备选']);

      final Character fromJsonOnly = Character(
        id: 'c4',
        worldId: 'world-1',
        name: 'J',
        cardJson: const <String, Object?>{
          'data': <String, Object?>{
            'personality': '仅 cardJson 内层性格',
            'description': '仅 cardJson 内层描述',
          },
        },
      );
      expect(fromJsonOnly.cardPersonality, '仅 cardJson 内层性格');
      expect(fromJsonOnly.cardDescription, '仅 cardJson 内层描述');
    });
  });

  group('withTavernCardFields 与导出无损同步', () {
    test('同步 extra/cardJson/cardRaw，保留未知扩展，导出不回退 speechStyle/world.setting/background', () {
      const String newMes =
          '<START>\n{{char}}: 修改后的第一句。\n{{user}}: 修改后的回答。\n<START>\n{{char}}: 收尾台词';
      final Character original = Character(
        id: 'char-edit',
        worldId: 'world-1',
        name: '林合',
        persona: '旧 persona',
        speechStyle: '用户原有的说话风格补充',
        background: '背景里不应被当成 creator_notes 导出',
        cardJson: const <String, Object?>{},
        extra: const <String, Object?>{
          'cardPersonality': '旧性格',
          'scenario': '旧场景（待清空）',
          'cardRaw': <String, Object?>{
            'name': '林合',
            'description': '原始描述',
            'personality': '原始性格',
            'extensions': <String, Object?>{
              'custom_keep_me': 'KEEP_999',
              'custom': <String, Object?>{
                'nested': <Object?>[
                  1,
                  2,
                  <String, Object?>{'deep': true},
                ],
              },
              'depth_prompt': <String, Object?>{'prompt': '旧深度', 'depth': 1, 'role': 'system'},
            },
          },
        },
      );

      final Character updated = original.withTavernCardFields(
        description: '编辑后的角色描述',
        personality: '编辑后的完整性格（非常独立）',
        scenario: '',
        mesExample: newMes,
        systemPrompt: '编辑后的系统提示',
        postHistoryInstructions: '编辑后的历史后指令',
        creatorNotes: '编辑后的作者说明',
        injectCreatorNotes: true,
        depthPrompt: const <String, Object?>{
          'prompt': '新深度提示',
          'depth': 7,
          'role': 'assistant',
        },
      );

      expect(updated.persona, '编辑后的角色描述', reason: 'persona 列同步 description');
      expect(updated.cardDescription, '编辑后的角色描述');
      expect(updated.cardPersonality, '编辑后的完整性格（非常独立）');
      expect(updated.speechStyle, '用户原有的说话风格补充', reason: 'withTavernCardFields 不动 speechStyle');
      expect(updated.cardScenario, '', reason: '显式传空串清空 scenario');
      expect(updated.mesExampleRaw, newMes);
      expect(updated.injectCreatorNotes, isTrue);
      expect(updated.depthPromptText, '新深度提示');
      expect(updated.depthPromptDepth, 7);
      expect(updated.depthPromptRole, 'assistant');

      expect(updated.cardJson, isNotEmpty, reason: '原 cardJson 为 {} 时写入更新后的 map');
      final Map<String, Object?> rawData = _dataOf(
        (updated.extra['cardRaw']! as Map).map((Object? k, Object? v) => MapEntry(k.toString(), v)),
      );
      final Map<String, Object?> jsonData = _dataOf(updated.cardJson);
      for (final Map<String, Object?> m in <Map<String, Object?>>[rawData, jsonData]) {
        expect(m['personality'], '编辑后的完整性格（非常独立）');
        expect(m['mes_example'], newMes);
        expect(m['scenario'], '');
        expect(m['system_prompt'], '编辑后的系统提示');
        expect(m['post_history_instructions'], '编辑后的历史后指令');
        expect(m['creator_notes'], '编辑后的作者说明');
        final Map<String, Object?> ext =
            (m['extensions']! as Map).map((Object? k, Object? v) => MapEntry(k.toString(), v));
        expect(ext['custom_keep_me'], 'KEEP_999');
        final Map<String, Object?> custom =
            (ext['custom']! as Map).map((Object? k, Object? v) => MapEntry(k.toString(), v));
        expect((custom['nested']! as List).length, 3);
        expect(((ext['depth_prompt']! as Map)['role']), 'assistant');
      }

      // Round-trip through SQLite row columns.
      final Character roundTripped = Character.fromRow(updated.toRow());
      expect(roundTripped.cardDescription, updated.cardDescription);
      expect(roundTripped.cardPersonality, updated.cardPersonality);
      expect(roundTripped.cardScenario, updated.cardScenario);
      expect(roundTripped.mesExampleRaw, updated.mesExampleRaw);
      expect(roundTripped.cardSystemPrompt, updated.cardSystemPrompt);
      expect(roundTripped.postHistoryInstructions, updated.postHistoryInstructions);
      expect(roundTripped.creatorNotesText, updated.creatorNotesText);
      expect(roundTripped.injectCreatorNotes, isTrue);
      expect(roundTripped.depthPromptText, '新深度提示');
      expect(roundTripped.depthPromptDepth, 7);
      expect(roundTripped.depthPromptRole, 'assistant');

      final CharacterCardExport export = CharacterCardExport(
        character: roundTripped,
        world: _world(),
      );
      final Map<String, Object?> data = export.buildData();
      expect(data['description'], '编辑后的角色描述');
      expect(data['personality'], '编辑后的完整性格（非常独立）');
      expect(data['scenario'], '', reason: '空 scenario 不得被 world.setting 覆盖');
      expect(data['mes_example'], newMes);
      expect(data['system_prompt'], '编辑后的系统提示');
      expect(data['post_history_instructions'], '编辑后的历史后指令');
      expect(data['creator_notes'], '编辑后的作者说明');
      expect(data.containsKey('data'), isFalse);
      final Map<String, Object?> ext =
          (data['extensions']! as Map).map((Object? k, Object? v) => MapEntry(k.toString(), v));
      expect(ext['custom_keep_me'], 'KEEP_999');
      expect(((ext['depth_prompt']! as Map)['prompt']), '新深度提示');

      // Also parse back through the card parser (V2 and V3).
      final CharacterCard? parsedV2 = parseCharacterCardJson(export.toJson());
      expect(parsedV2?.personality, '编辑后的完整性格（非常独立）');
      expect(parsedV2?.messageExample, newMes);
      expect(parsedV2?.scenario, '');
      final CharacterCard? parsedV3 = parseCharacterCardJson(export.toJson(v3: true));
      expect(parsedV3?.messageExample, newMes);
      expect(parsedV3?.postHistoryInstructions, '编辑后的历史后指令');
    });

    test('包装 cardRaw/cardJson 保持 V2/V3 包装、同步顶层同名键且不污染 buildData', () {
      final Character original = Character(
        id: 'c-wrap',
        worldId: 'world-1',
        name: '包装卡',
        persona: '包装描述',
        cardJson: const <String, Object?>{
          'spec': 'chara_card_v2',
          'spec_version': '2.0',
          'data': <String, Object?>{
            'description': '包装描述',
            'personality': '包装性格',
            'extensions': <String, Object?>{'custom_keep_me': 'KEEP_WRAP'},
          },
        },
        extra: const <String, Object?>{
          'cardRaw': <String, Object?>{
            'spec': 'chara_card_v2',
            'spec_version': '2.0',
            'description': '顶层镜像描述',
            'data': <String, Object?>{
              'description': '包装描述',
              'personality': '包装性格',
              'extensions': <String, Object?>{'custom_keep_me': 'KEEP_WRAP'},
            },
          },
        },
      );
      final Character updated = original.withTavernCardFields(
        description: '新包装描述',
        personality: '新包装性格',
      );
      expect(updated.cardJson['spec'], 'chara_card_v2');
      expect(updated.cardJson['spec_version'], '2.0');
      expect(updated.cardJson.containsKey('personality'), isFalse, reason: '原本不存在的顶层键不强行添加');
      expect((updated.cardJson['data']! as Map)['personality'], '新包装性格');
      final Map<String, Object?> rawMap = (updated.extra['cardRaw']! as Map)
          .map((Object? k, Object? v) => MapEntry(k.toString(), v));
      expect(rawMap['description'], '新包装描述', reason: '原本存在的顶层同名键同步更新');
      expect((rawMap['data']! as Map)['personality'], '新包装性格');

      final Map<String, Object?> exported = CharacterCardExport(
        character: updated,
        world: _world(),
      ).buildData();
      expect(exported.containsKey('data'), isFalse);
      expect(exported.containsKey('spec'), isFalse);
      expect(exported['personality'], '新包装性格');
      expect(exported['description'], '新包装描述');
      expect((exported['extensions']! as Map)['custom_keep_me'], 'KEEP_WRAP');
    });

    test('备选开场白合并规则：无 settings 与只有单条 settings.greetings 都不丢 alternates', () {
      final Character c = Character(
        id: 'c-greet',
        worldId: 'world-1',
        name: 'G',
        extra: const <String, Object?>{
          'firstMessage': '首条开场',
          'alternateGreetings': <String>['备选 A', '备选 B'],
        },
      );
      final Map<String, Object?> noSettings =
          CharacterCardExport(character: c, world: _world()).buildData();
      expect(noSettings['first_mes'], '首条开场');
      expect(noSettings['alternate_greetings'], <String>['备选 A', '备选 B']);

      final Map<String, Object?> singleSetting = CharacterCardExport(
        character: c,
        world: _world(),
        settings: const StorySettings(greetings: <String>['选中的首条']),
      ).buildData();
      expect(singleSetting['first_mes'], '选中的首条');
      expect(singleSetting['alternate_greetings'], containsAll(<String>['备选 A', '备选 B']));

      final Map<String, Object?> multiSetting = CharacterCardExport(
        character: c,
        world: _world(),
        settings: const StorySettings(greetings: <String>['选中的首条', '第二条开场']),
      ).buildData();
      expect(multiSetting['alternate_greetings'], containsAll(<String>['第二条开场', '备选 A', '备选 B']));
    });
  });

  group('CharacterCardPage 编辑页绑定与保存', () {
    testWidgets('性格框绑定完整 personality 而非 speechStyle，保存同步 cardJson/cardRaw 且不覆盖 speechStyle',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1200, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final AppDatabase db = AppDatabase.inMemory();
      final AppRuntime rt = AppRuntime.fromDatabase(db, secrets: MemorySecretStore());
      addTearDown(rt.close);

      rt.worlds.upsert(_world());
      const String fullDescription = '完整角色描述：雨港警局的年轻警探，观察力敏锐。';
      const String fullPersonality = '完整性格：外冷内热，对真相极度执着，绝不轻易表露脆弱。';
      const String speechSupplement = '旧导入污染：外冷内热，对真相极度执着…';
      const String originalMes = '<START>\n{{char}}: 原始第一句。\n{{user}}: 原始回应。';
      rt.worlds.upsertCharacter(
        Character(
          id: 'char-ui',
          worldId: 'world-1',
          name: '林合',
          persona: fullDescription,
          speechStyle: speechSupplement,
          extra: const <String, Object?>{
            'cardDescription': fullDescription,
            'cardPersonality': fullPersonality,
            'messageExample': originalMes,
            'scenario': '雨港',
            'creatorNotes': '作者原始注释',
            'cardRaw': <String, Object?>{
              'description': fullDescription,
              'personality': fullPersonality,
              'mes_example': originalMes,
              'extensions': <String, Object?>{'custom_keep_me': 'KEEP_999'},
            },
          },
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: <Override>[
            runtimeProvider.overrideWithValue(rt),
            stringsProvider.overrideWithValue(AppStrings.zh),
          ],
          child: MaterialApp(
            theme: ThemeData(useMaterial3: true),
            home: const CharacterCardPage(worldId: 'world-1', characterId: 'char-ui'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final Finder personalityField = find.widgetWithText(TextField, '性格 (personality)');
      expect(personalityField, findsOneWidget);
      expect(tester.widget<TextField>(personalityField).controller!.text, fullPersonality);
      expect(tester.widget<TextField>(personalityField).controller!.text, isNot(speechSupplement));

      final Finder speechField = find.widgetWithText(TextField, '说话风格补充 (speechStyle，可选)');
      expect(tester.widget<TextField>(speechField).controller!.text, speechSupplement);

      final Finder mesField = find.widgetWithText(TextField, '完整台词样例 (mes_example)');
      expect(tester.widget<TextField>(mesField).controller!.text, originalMes);

      await tester.enterText(personalityField, '保存后的全新性格全文');
      const String editedMes =
          '<START>\n{{char}}: 新台词 A。\n{{user}}: 新回应 B。\n<START>\n{{char}}: 新台词 C。';
      await tester.enterText(mesField, editedMes);

      final Finder saveButton = find.widgetWithText(FilledButton, '保存角色卡字段');
      await tester.scrollUntilVisible(saveButton, 300, scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(saveButton);
      await tester.pumpAndSettle();
      await tester.tap(saveButton);
      await tester.pumpAndSettle();

      final Character saved = rt.worlds.characterById('char-ui')!;
      expect(saved.cardPersonality, '保存后的全新性格全文');
      expect(saved.extra['cardPersonality'], '保存后的全新性格全文');
      expect(saved.speechStyle, speechSupplement, reason: '保存性格不得覆盖 speechStyle');
      expect(saved.mesExampleRaw, editedMes);
      expect(_dataOf(saved.cardJson)['personality'], '保存后的全新性格全文');
      final Map<String, Object?> raw =
          (saved.extra['cardRaw']! as Map).map((Object? k, Object? v) => MapEntry(k.toString(), v));
      expect(_dataOf(raw)['mes_example'], editedMes);
      expect((raw['extensions']! as Map)['custom_keep_me'], 'KEEP_999');

      final Map<String, Object?> exported =
          CharacterCardExport(character: saved, world: _world()).buildData();
      expect(exported['personality'], '保存后的全新性格全文');
      expect(exported['mes_example'], editedMes);

      // Repair menu entry in AppBar opens the repair sheet.
      final Finder repairButton = find.byTooltip('角色卡字段修复工具');
      expect(repairButton, findsOneWidget);
      await tester.tap(repairButton);
      await tester.pumpAndSettle();
      expect(find.text('旧导入字段修复'), findsOneWidget);
    });
  });
}
