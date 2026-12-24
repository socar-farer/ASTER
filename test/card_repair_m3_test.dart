import 'dart:io';

import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/card_field_repair_service.dart';
import 'package:aster_rp/core/tavern/character_card_export.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/home/card_repair_sheet.dart';
import 'package:aster_rp/l10n/strings.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final DateTime _now = DateTime.utc(2026, 12, 24, 11);

final String _personalityA = List<String>.filled(14, '她外冷内热、观察力敏锐、对谎言零容忍、护短且克制。').join();
final String _personalityB = List<String>.filled(14, '他沉稳寡言，只在关键时刻开口，语气平静却带着不容置疑的力量。').join();
const String _personalityC = '高智商犯罪心理学家，思维缜密，喜欢拼图与古典乐。';

final String _creatorNotesA =
    '${List<String>.filled(12, '作者寄语：本作节奏慢热，伏笔众多，人物关系复杂，请耐心品味每一处细节与隐喻。').join()}尾部绝密暗号TOKEN_TAIL_777';
const String _creatorNotesC = '作者备注：轻松日常向小甜饼，请放心食用。';
final String _cardDescriptionA = List<String>.filled(5, '北境钟表匠世家的次女，左手无名指有旧伤，擅长修理精密机械与开锁。').join();

String _excerpt(String text, int max) => CardFieldRepairService.importerExcerpt(text, max);

World _world() => World(
      id: 'world-repair',
      title: '修复测试世界',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: _now,
      updatedAt: _now,
    );

AppRuntime _inMemoryRuntime() => AppRuntime.fromDatabase(
      AppDatabase.inMemory(),
      secrets: MemorySecretStore(),
    );

/// Seeds characters A / B / C and the polluted default player persona.
void _seedLegacyFixture(AppRuntime rt) {
  rt.worlds.upsert(_world());

  // A: exact legacy importer products in speechStyle and background; cardJson is
  // still '{}' like the old importer left it; raw card lives in extra.cardRaw.
  rt.worlds.upsertCharacter(
    Character(
      id: 'char-a',
      worldId: 'world-repair',
      name: '角色A',
      persona: _cardDescriptionA,
      speechStyle: _excerpt(_personalityA, 240),
      background: _excerpt(_creatorNotesA, 400),
      extra: <String, Object?>{
        'cardDescription': _cardDescriptionA,
        'cardPersonality': _personalityA,
        'creatorNotes': _creatorNotesA,
        'cardRaw': <String, Object?>{
          'name': '角色A',
          'description': _cardDescriptionA,
          'personality': _personalityA,
          'creator_notes': _creatorNotesA,
          'extensions': <String, Object?>{'custom_keep_me': 'KEEP_A'},
        },
      },
    ),
  );

  // B: speechStyle derived from personality excerpt but manually edited later;
  // background is a user's own background (unrelated to creator_notes).
  rt.worlds.upsertCharacter(
    Character(
      id: 'char-b',
      worldId: 'world-repair',
      name: '角色B',
      persona: '角色B的描述',
      speechStyle: '${_excerpt(_personalityB, 240)}（用户手改：生气时会敲桌面）',
      background: '用户亲手写的背景：在码头开了十年酒馆，熟知走私航线。',
      extra: <String, Object?>{
        'cardPersonality': _personalityB,
        'creatorNotes': 'B 的作者说明，与背景完全不同。',
      },
    ),
  );

  // C: pure hand-written speechStyle and background completely unrelated to card fields.
  rt.worlds.upsertCharacter(
    Character(
      id: 'char-c',
      worldId: 'world-repair',
      name: '角色C',
      persona: '角色C的描述，与 A 完全不同',
      speechStyle: '语气轻快活泼，爱用叠词和语气词，句尾常常带喵～',
      background: '纯正手填背景：南方海岛出身的灯塔守夜人之子，熟悉潮汐。',
      extra: const <String, Object?>{
        'cardPersonality': _personalityC,
        'creatorNotes': _creatorNotesC,
      },
    ),
  );

  rt.worlds.upsertPersona(
    Persona(
      id: 'persona-import',
      worldId: 'world-repair',
      name: '旅人',
      description: _excerpt(_cardDescriptionA, 120),
    ),
  );
  rt.worlds.upsertPersona(
    const Persona(
      id: 'persona-clean',
      worldId: 'world-repair',
      name: '自设旅人',
      description: '玩家认真手写的身份背景，不应被扫描到。',
    ),
  );
}

CardFieldRepairItem _itemFor(
  List<CardFieldRepairItem> items, {
  required String characterId,
  required String field,
}) =>
    items.singleWhere(
      (CardFieldRepairItem e) => e.characterId == characterId && e.field == field,
    );

void main() {
  group('CardFieldRepairService scan / apply / undo', () {
    test('scan 区分精确导入器产物、疑似手改与纯手写，Persona 一律默认不勾', () {
      final AppRuntime rt = _inMemoryRuntime();
      addTearDown(rt.close);
      _seedLegacyFixture(rt);
      final CardFieldRepairService service = CardFieldRepairService(rt);

      final List<CardFieldRepairItem> items = service.scan(worldId: 'world-repair');

      final CardFieldRepairItem aPers =
          _itemFor(items, characterId: 'char-a', field: 'personality');
      expect(aPers.defaultSelected, isTrue);
      expect(aPers.userModifiedSuspected, isFalse);
      expect(aPers.reason, 'importer_excerpt_exact');
      expect(aPers.restoredValue, _personalityA);
      expect(aPers.currentValue, _excerpt(_personalityA, 240));

      final CardFieldRepairItem aBg = _itemFor(items, characterId: 'char-a', field: 'background');
      expect(aBg.defaultSelected, isTrue);
      expect(aBg.userModifiedSuspected, isFalse);
      expect(aBg.restoredValue, _creatorNotesA);

      final CardFieldRepairItem bPers =
          _itemFor(items, characterId: 'char-b', field: 'personality');
      expect(bPers.defaultSelected, isFalse);
      expect(bPers.userModifiedSuspected, isTrue);
      expect(bPers.reason, 'possible_manual_edit');

      expect(
          items.where(
              (CardFieldRepairItem e) => e.characterId == 'char-b' && e.field == 'background'),
          isEmpty,
          reason: 'B 的背景是用户手写，与作者说明无关，不应列为候选');
      expect(items.where((CardFieldRepairItem e) => e.characterId == 'char-c'), isEmpty,
          reason: 'C 的说话风格与背景均与性格/作者注释无关，不产生修复项');

      final List<CardFieldRepairItem> personaItems =
          items.where((CardFieldRepairItem e) => e.field == 'personaDescription').toList();
      expect(personaItems.length, 1);
      expect(personaItems.single.personaId, 'persona-import');
      expect(personaItems.single.defaultSelected, isFalse, reason: '玩家 Persona 默认不勾，由用户决定');
      expect(personaItems.single.restoredValue, '');
      expect(items.where((CardFieldRepairItem e) => e.personaId == 'persona-clean'), isEmpty);

      // Preview helper respects forced and excluded keys.
      final CardFieldRepairPreview preview = CardFieldRepairPreview(items: items);
      final Set<String> forced = <String>{bPers.key};
      final Set<String> excluded = <String>{aBg.key};
      final List<CardFieldRepairItem> chosen = preview.selectedItems(forced, excluded);
      expect(chosen.map((CardFieldRepairItem e) => e.key),
          containsAll(<String>[aPers.key, bPers.key]));
      expect(chosen.map((CardFieldRepairItem e) => e.key), isNot(contains(aBg.key)));

      // Single character filter and single world filter.
      expect(
          service
              .scan(characterId: 'char-a')
              .every((CardFieldRepairItem e) => e.characterId == 'char-a'),
          isTrue);
      expect(service.scan(characterId: 'nonexistent'), isEmpty);
    });

    test('只应用默认项修复 A 并同步 card_json 导出；跨数据库重开 AppRuntime 撤销恢复字节原值', () async {
      final Directory tempDir = await Directory.systemTemp.createTemp('card_repair_undo_test_');
      final String dbPath = '${tempDir.path}/repair.sqlite';
      AppRuntime? rt = await AppRuntime.open(dbPath: dbPath, secrets: MemorySecretStore());
      try {
        _seedLegacyFixture(rt);
        final Map<String, Object?> beforeARow = rt.worlds.characterById('char-a')!.toRow();
        final Map<String, Object?> beforeBRow = rt.worlds.characterById('char-b')!.toRow();
        final Map<String, Object?> beforePersonaRow =
            rt.worlds.personaById('persona-import')!.toRow();

        final CardFieldRepairService service = CardFieldRepairService(rt);
        expect(service.hasUndo(), isFalse);
        final List<CardFieldRepairItem> items = service.scan(worldId: 'world-repair');
        final List<CardFieldRepairItem> defaults =
            items.where((CardFieldRepairItem e) => e.defaultSelected).toList(growable: false);
        expect(defaults.length, 2);

        final CardRepairApplyResult result = service.apply(defaults);
        expect(result.appliedCount, 2);
        expect(service.hasUndo(), isTrue);

        final Character afterA = rt.worlds.characterById('char-a')!;
        expect(afterA.cardPersonality, _personalityA);
        expect(afterA.speechStyle, '', reason: '被污染的 speechStyle 清空为干净补充字段');
        expect(afterA.creatorNotesText, _creatorNotesA);
        expect(afterA.background, '', reason: '被污染的背景清空，暗号不再从 background 漏进 prompt');
        expect(afterA.cardJson, isNotEmpty, reason: 'card_json 同步写入更新后的卡数据');
        final Map<String, Object?> cardData = afterA.cardJson['data'] is Map
            ? (afterA.cardJson['data']! as Map)
                .map((Object? k, Object? v) => MapEntry(k.toString(), v))
            : afterA.cardJson;
        expect(cardData['personality'], _personalityA);
        expect(cardData['creator_notes'], _creatorNotesA);
        expect((cardData['extensions']! as Map)['custom_keep_me'], 'KEEP_A');

        final Map<String, Object?> exported =
            CharacterCardExport(character: afterA, world: _world()).buildData();
        expect(exported['personality'], _personalityA);
        expect(exported['creator_notes'], _creatorNotesA);
        expect('${exported['creator_notes']}', contains('TOKEN_TAIL_777'));
        final Map<Object?, Object?> aster =
            (exported['extensions']! as Map)['aster']! as Map<Object?, Object?>;
        expect(aster['background'], '', reason: '导出 aster 扩展里的背景也不再带作者说明暗号');
        expect(aster['speechStyle'], '', reason: '导出 aster 扩展里的说话风格不再被性格摘录占用');

        expect(rt.worlds.characterById('char-b')!.toRow(), beforeBRow, reason: 'B 未被默认修复改动');
        expect(rt.worlds.personaById('persona-import')!.toRow(), beforePersonaRow,
            reason: 'Persona 未被默认修复改动');

        // Empty apply is a no-op and must NOT clobber the good undo snapshot.
        expect(service.apply(const <CardFieldRepairItem>[]).appliedCount, 0);
        expect(service.hasUndo(), isTrue);

        // Simulate full app restart: close DB and open a brand-new AppRuntime on the same file.
        await rt.close();
        rt = null;
        final AppRuntime reopened =
            await AppRuntime.open(dbPath: dbPath, secrets: MemorySecretStore());
        try {
          final CardFieldRepairService freshService = CardFieldRepairService(reopened);
          expect(freshService.hasUndo(), isTrue, reason: '撤销快照存 app_meta，跨重启仍在');
          expect(freshService.undoLast(), isTrue);

          final Map<String, Object?> restoredARow =
              reopened.worlds.characterById('char-a')!.toRow();
          expect(restoredARow, beforeARow, reason: 'A 的 speechStyle/background 等整行字节原值恢复');
          expect(reopened.worlds.characterById('char-b')!.toRow(), beforeBRow);
          expect(reopened.worlds.personaById('persona-import')!.toRow(), beforePersonaRow);
          expect(freshService.hasUndo(), isFalse);
          expect(freshService.undoLast(), isFalse);
        } finally {
          await reopened.close();
        }
      } finally {
        if (rt != null) await rt.close();
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      }
    });

    test('强制勾选 B 与玩家 Persona 后 apply 生效，新 service 实例 undoLast 恢复', () {
      final AppRuntime rt = _inMemoryRuntime();
      addTearDown(rt.close);
      _seedLegacyFixture(rt);

      final CardFieldRepairService service = CardFieldRepairService(rt);
      final Map<String, Object?> bBefore = rt.worlds.characterById('char-b')!.toRow();
      final Map<String, Object?> personaBefore = rt.worlds.personaById('persona-import')!.toRow();

      final List<CardFieldRepairItem> items = service.scan(worldId: 'world-repair');
      final List<CardFieldRepairItem> forced = items
          .where((CardFieldRepairItem e) =>
              (e.characterId == 'char-b' && e.field == 'personality') ||
              e.field == 'personaDescription')
          .toList(growable: false);
      expect(forced.length, 2);

      final CardRepairApplyResult applied = service.apply(forced);
      expect(applied.appliedCount, 2);

      final Character bAfter = rt.worlds.characterById('char-b')!;
      expect(bAfter.cardPersonality, _personalityB);
      expect(bAfter.speechStyle, '');
      expect(rt.worlds.personaById('persona-import')!.description, '');
      expect(rt.worlds.personaById('persona-import')!.name, '旅人');

      // New service instance (simulating a separate entry point after restart).
      final CardFieldRepairService anotherInstance =
          CardFieldRepairService(AppRuntime.fromDatabase(rt.db, secrets: MemorySecretStore()));
      expect(anotherInstance.hasUndo(), isTrue);
      expect(anotherInstance.undoLast(), isTrue);
      expect(rt.worlds.characterById('char-b')!.toRow(), bBefore);
      expect(rt.worlds.personaById('persona-import')!.toRow(), personaBefore);
      expect(anotherInstance.hasUndo(), isFalse);
    });

    test('兼容 cardRaw 为完整 V2 包装且 cardJson 为空的旧数据修复', () {
      final AppRuntime rt = _inMemoryRuntime();
      addTearDown(rt.close);
      rt.worlds.upsert(_world());
      rt.worlds.upsertCharacter(
        Character(
          id: 'char-wrapped',
          worldId: 'world-repair',
          name: '包装角色',
          persona: '描述',
          speechStyle: _excerpt(_personalityA, 240),
          cardJson: const <String, Object?>{},
          extra: <String, Object?>{
            'cardRaw': <String, Object?>{
              'spec': 'chara_card_v2',
              'spec_version': '2.0',
              'data': <String, Object?>{
                'name': '包装角色',
                'description': '描述',
                'personality': _personalityA,
                'extensions': <String, Object?>{'custom_keep_me': 'KEEP_WRAP_1'},
              },
            },
          },
        ),
      );
      final CardFieldRepairService service = CardFieldRepairService(rt);
      final List<CardFieldRepairItem> items = service.scan(worldId: 'world-repair');
      expect(items.single.field, 'personality');
      expect(items.single.restoredValue, _personalityA);

      service.apply(items);
      final Character after = rt.worlds.characterById('char-wrapped')!;
      expect(after.speechStyle, '');
      expect(after.cardPersonality, _personalityA);
      expect(after.cardJson['spec'], 'chara_card_v2', reason: 'cardJson 使用更新后的包装 map');
      expect((after.cardJson['data']! as Map)['personality'], _personalityA);
      expect(((after.cardJson['data']! as Map)['extensions']! as Map)['custom_keep_me'],
          'KEEP_WRAP_1');
      final Map<String, Object?> data =
          CharacterCardExport(character: after, world: _world()).buildData();
      expect(data['personality'], _personalityA);
      expect(data.containsKey('data'), isFalse);

      expect(service.undoLast(), isTrue);
      expect(rt.worlds.characterById('char-wrapped')!.speechStyle, _excerpt(_personalityA, 240));
    });
  });

  group('修复预览 UI（360x780 窄屏）', () {
    testWidgets('默认勾选、切换/只勾默认项、修复与撤销按钮正常工作且无 overflow', (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final AppRuntime rt = _inMemoryRuntime();
      addTearDown(rt.close);
      _seedLegacyFixture(rt);

      final CardFieldRepairService service = CardFieldRepairService(rt);
      final List<CardFieldRepairItem> initialItems = service.scan(worldId: 'world-repair');
      final CardFieldRepairItem aPers =
          _itemFor(initialItems, characterId: 'char-a', field: 'personality');
      final CardFieldRepairItem aBg =
          _itemFor(initialItems, characterId: 'char-a', field: 'background');
      final CardFieldRepairItem bPers =
          _itemFor(initialItems, characterId: 'char-b', field: 'personality');
      final CardFieldRepairItem personaItem =
          initialItems.firstWhere((CardFieldRepairItem e) => e.field == 'personaDescription');

      await tester.pumpWidget(
        ProviderScope(
          overrides: <Override>[
            runtimeProvider.overrideWithValue(rt),
            stringsProvider.overrideWithValue(AppStrings.zh),
          ],
          child: MaterialApp(
            theme: ThemeData(useMaterial3: true),
            home: Scaffold(
              body: Center(
                child: Builder(
                  builder: (BuildContext context) => ElevatedButton(
                    onPressed: () => showCardFieldRepairSheet(context, worldId: 'world-repair'),
                    child: const Text('打开修复'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开修复'));
      await tester.pumpAndSettle();

      expect(find.text('旧导入字段修复'), findsOneWidget);
      expect(tester.takeException(), isNull);

      Finder checkboxFinder(String itemKey) =>
          find.byKey(ValueKey<String>('cardRepairCheckbox:$itemKey'));
      final Finder listFinder = find.byType(ListView).last;
      final Finder listScrollable = find.descendant(
        of: listFinder,
        matching: find.byType(Scrollable),
      );

      Future<Finder> revealCheckbox(String itemKey) async {
        final Finder f = checkboxFinder(itemKey);
        if (f.evaluate().isEmpty) {
          await tester.drag(listFinder, const Offset(0, 5000));
          await tester.pumpAndSettle();
          if (f.evaluate().isEmpty) {
            await tester.scrollUntilVisible(f, 120, scrollable: listScrollable);
            await tester.pumpAndSettle();
          }
        }
        await tester.ensureVisible(f);
        await tester.pumpAndSettle();
        return f;
      }

      Future<bool> checkboxValue(String itemKey) async {
        final Finder f = await revealCheckbox(itemKey);
        return tester.widget<Checkbox>(f).value!;
      }

      Future<void> tapCheckbox(String itemKey) async {
        final Finder f = await revealCheckbox(itemKey);
        await tester.tap(f);
        await tester.pumpAndSettle();
      }

      expect(await checkboxValue(aPers.key), isTrue);
      expect(await checkboxValue(aBg.key), isTrue);
      expect(await checkboxValue(bPers.key), isFalse);
      expect(find.text('疑似后续手改，默认不勾'), findsOneWidget);
      expect(await checkboxValue(personaItem.key), isFalse);
      expect(find.text('已选 2 项'), findsOneWidget);

      // Uncheck A background.
      await tapCheckbox(aBg.key);
      expect(await checkboxValue(aBg.key), isFalse);
      expect(find.text('已选 1 项'), findsOneWidget);

      // Reset to defaults (bring top controls back into view).
      await tester.drag(listFinder, const Offset(0, 5000));
      await tester.pumpAndSettle();
      await tester.tap(find.text('只勾默认项'));
      await tester.pumpAndSettle();
      expect(await checkboxValue(aBg.key), isTrue);
      expect(find.text('已选 2 项'), findsOneWidget);

      // Force-check player persona item.
      await tapCheckbox(personaItem.key);
      expect(await checkboxValue(personaItem.key), isTrue);
      expect(find.text('已选 3 项'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Apply selected (A personality, A background, Persona).
      final Finder applyButton = find.byKey(const ValueKey<String>('cardRepairApplyButton'));
      await tester.tap(applyButton);
      await tester.pumpAndSettle();

      final Character afterA = rt.worlds.characterById('char-a')!;
      expect(afterA.speechStyle, '');
      expect(afterA.background, '');
      expect(afterA.cardPersonality, _personalityA);
      expect(rt.worlds.personaById('persona-import')!.description, '');
      expect(rt.worlds.characterById('char-b')!.speechStyle, isNotEmpty, reason: 'B 未勾选未被修改');
      expect(find.byKey(const ValueKey<String>('cardRepairUndoButton')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Undo via button + confirmation dialog.
      final Finder undoButton = find.byKey(const ValueKey<String>('cardRepairUndoButton'));
      await tester.tap(undoButton);
      await tester.pumpAndSettle();
      expect(find.text('撤销上次字段修复？'), findsOneWidget);

      final Finder confirmButton = find.widgetWithText(FilledButton, '确认');
      await tester.tap(confirmButton);
      await tester.pumpAndSettle();

      final Character restoredA = rt.worlds.characterById('char-a')!;
      expect(restoredA.speechStyle, _excerpt(_personalityA, 240));
      expect(restoredA.background, _excerpt(_creatorNotesA, 400));
      expect(
          rt.worlds.personaById('persona-import')!.description, _excerpt(_cardDescriptionA, 120));
      expect(service.hasUndo(), isFalse);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey<String>('cardRepairUndoButton')), findsNothing);
    });
  });
}
