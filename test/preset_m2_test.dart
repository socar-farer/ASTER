import 'dart:convert';
import 'dart:io';

import 'package:aster_rp/core/domain/common.dart' show jsonEquals;
import 'package:aster_rp/core/domain/preset.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/presets_dao.dart';
import 'package:aster_rp/core/services/preset_bridge.dart';
import 'package:aster_rp/core/tavern/preset.dart' as tavern;
import 'package:flutter_test/flutter_test.dart';

final DateTime _now = DateTime.utc(2026, 12, 24, 12);

String _fixtureText() => File('test/fixtures/tavern_preset_complex.json').readAsStringSync();

Map<String, Object?> _asMap(Object? value) => value is Map
    ? value.map((Object? k, Object? v) => MapEntry<String, Object?>('$k', v))
    : <String, Object?>{};

Preset _preset(
  String id, {
  String? storyId,
  bool enabled = true,
  bool isDefault = false,
}) =>
    Preset(
      id: id,
      storyId: storyId,
      name: id,
      enabled: enabled,
      isDefault: isDefault,
      createdAt: _now,
      updatedAt: _now,
    );

void main() {
  group('M2 Tavern preset parsing and prompt_order groups', () {
    test('multi-group prompt_order keeps every group and group enabled overrides', () {
      final tavern.TavernPreset parsed = tavern.parsePresetJson(_fixtureText())!;
      expect(parsed.selectedPromptOrderGroupKey, '100001');
      expect(parsed.promptOrderCharacterId, '100001');
      expect(parsed.promptOrderGroups.keys, containsAll(<String>['100001', '100002']));
      expect(parsed.promptOrderRawGroups, hasLength(2));
      final List<Object?> group1RawOrder =
          _asMap(parsed.promptOrderGroups['100001'])['order']! as List<Object?>;
      expect(parsed.promptOrder, hasLength(group1RawOrder.length));
      expect(parsed.promptOrder.length, greaterThan(10));
      expect(parsed.promptOrder.indexOf('jailbreak'),
          greaterThan(parsed.promptOrder.indexOf('chatHistory')));

      final tavern.TavernPromptBlock conditional = parsed.prompts.firstWhere(
        (tavern.TavernPromptBlock b) => b.identifier == 'conditional',
      );
      expect(conditional.enabled, isTrue,
          reason: 'selected order item enabled=true overrides raw false');
      expect(conditional.inPromptOrder, isTrue);

      final tavern.TavernPreset preferred =
          tavern.parsePresetJson(_fixtureText(), preferredCharacterId: '100002')!;
      expect(preferred.selectedPromptOrderGroupKey, '100002');
      expect(preferred.promptOrder.first, 'main');
      expect(preferred.prompts.firstWhere((b) => b.identifier == 'main').enabled, isFalse);
      expect(preferred.prompts.firstWhere((b) => b.identifier == 'depthUserNote').enabled, isFalse);
      final tavern.TavernPromptBlock unlistedInGroup2 =
          preferred.prompts.firstWhere((b) => b.identifier == 'conditional');
      expect(unlistedInGroup2.inPromptOrder, isFalse);
      expect(preferred.promptOrder, isNot(contains('conditional')));
      expect(preferred.promptOrderGroups, hasLength(2));

      final Preset domain = presetFromTavern(
        parsed,
        id: 'p-multi',
        storyId: 'story-1',
        now: _now,
        preferredCharacterId: '100002',
      );
      expect(domain.source, 'tavern_import');
      expect(domain.activePromptOrderCharacterId, '100002');
      expect(domain.promptOrder, preferred.promptOrder);
      expect(domain.promptOrderGroups, hasLength(2));
      expect(domain.blocks.firstWhere((b) => b.identifier == 'main').enabled, isFalse);
      expect(domain.blocks.firstWhere((b) => b.identifier == 'jailbreak').marker, isEmpty);
      expect(domain.blocks.firstWhere((b) => b.identifier == 'worldInfoBefore').marker,
          'worldInfoBefore');
      expect(unlistedBlocksOf(domain).map((b) => b.identifier), contains('conditional'));

      // Database JSON columns keep group maps, order and internal active key.
      final Preset fromRow = Preset.fromRow(domain.toRow());
      expect(fromRow.promptOrder, domain.promptOrder);
      expect(fromRow.promptOrderGroups.keys, domain.promptOrderGroups.keys);
      expect(fromRow.activePromptOrderCharacterId, '100002');
      expect(jsonEquals(fromRow.samplingJson, domain.samplingJson), isTrue);
    });

    test('group selection priority and extensions position fallback', () {
      final String json = jsonEncode(<String, Object?>{
        'prompts': <Object?>[
          <String, Object?>{
            'id': 'posBlock',
            'name': 'Position',
            'content': 'content',
            'role': 'not-a-role',
            'enabled': true,
            'extensions': <String, Object?>{
              'position': 'inChat',
              'depth': 9,
              'injection_order': 5,
              'custom': <String, Object?>{'x': 1},
            },
          },
          <String, Object?>{'identifier': 'anchor', 'content': 'a'},
        ],
        'prompt_order': <Object?>[
          <String, Object?>{
            'character_id': '100001',
            'order': <Object?>[
              <String, Object?>{'identifier': 'anchor', 'enabled': true},
            ],
          },
          <String, Object?>{
            'character_id': 777,
            'order': <Object?>[
              <String, Object?>{'identifier': 'posBlock', 'enabled': true},
            ],
          },
        ],
        'authors_note': 'plain string note',
        'prefill': <String, Object?>{'content': 'map prefill'},
      });
      // No main/chatHistory in the first group, so the rule prefers chatHistory/main
      // (none) then character_id 100001.
      final tavern.TavernPreset parsed = tavern.parsePresetJson(json)!;
      expect(parsed.selectedPromptOrderGroupKey, '100001');
      expect(parsed.promptOrder, <String>['anchor']);
      final tavern.TavernPromptBlock pos =
          parsed.prompts.firstWhere((tavern.TavernPromptBlock b) => b.identifier == 'posBlock');
      expect(pos.role, 'system');
      expect(pos.injectionPosition, 1);
      expect(pos.depth, 9);
      expect(pos.injectionOrder, 5);
      expect(_asMap(pos.rawExtensions['extensions'])['custom'], <String, Object?>{'x': 1});
      expect(parsed.authorsNote, 'plain string note');
      expect(parsed.prefill, 'map prefill');

      final Map<String, Object?> exported = _asMap(jsonDecode(tavern.exportPresetJson(parsed)));
      final List<Object?> groups = exported['prompt_order']! as List<Object?>;
      expect(groups, hasLength(2));
      expect(_asMap(groups.first)['character_id'], '100001');
      expect(_asMap(groups[1])['character_id'], 777);
      final List<Object?> outPrompts = exported['prompts']! as List<Object?>;
      final Map<String, Object?> outPos = _asMap(outPrompts.firstWhere(
        (Object? item) => _asMap(item)['identifier'] == 'posBlock',
      ));
      expect(outPos['injection_position'], 1);
      expect(_asMap(_asMap(outPos['extensions'])['custom']), <String, Object?>{'x': 1});
      expect(exported['authors_note'], 'plain string note');
      expect(exported['prefill'], 'map prefill');
    });
  });

  group('M2 lossless bridge round-trip', () {
    test('fixture survives bridge edit -> export -> parse -> bridge import', () {
      final Map<String, Object?> originalRoot = _asMap(jsonDecode(_fixtureText()));
      final List<Object?> originalGroups = originalRoot['prompt_order']! as List<Object?>;
      final tavern.TavernPreset parsed = tavern.parsePresetJson(_fixtureText())!;
      final Preset imported = presetFromTavern(parsed, id: 'lossless-1', now: _now);

      final List<PresetBlock> blocks = <PresetBlock>[
        for (final PresetBlock b in imported.blocks)
          b.identifier == 'jailbreak' ? b.copyWith(content: 'MODIFIED JAILBREAK FOR {{char}}') : b,
      ];
      final List<String> order = List<String>.of(imported.promptOrder)
        ..remove('roleUserBlock')
        ..remove('jailbreak')
        ..insert(1, 'jailbreak');
      final Preset edited = imported.copyWith(
        blocks: blocks,
        promptOrder: order,
        prefill: 'EDITED PREFILL',
        authorsNote: 'EDITED AUTHOR NOTE',
        authorsNoteDepth: 8,
        rawExtensions: <String, Object?>{
          ...imported.rawExtensions,
          'custom_top_label': 'edited-top-label',
        },
      );

      final String exportedJson = exportPresetToTavernJson(edited);
      final Map<String, Object?> exported = _asMap(jsonDecode(exportedJson));
      expect(exported.keys.any((String k) => k.startsWith('__aster_')), isFalse);
      expect(jsonEquals(exported['custom_top_field'], originalRoot['custom_top_field']), isTrue);
      expect(exported['custom_top_label'], 'edited-top-label');
      expect(jsonEquals(exported['extensions'], originalRoot['extensions']), isTrue);

      final List<Object?> groups = exported['prompt_order']! as List<Object?>;
      expect(groups, hasLength(2));
      final Map<String, Object?> group0 = _asMap(groups[0]);
      final Map<String, Object?> group1 = _asMap(groups[1]);
      expect(group0['character_id'], 100001, reason: 'character_id keeps original int type');
      expect(group1['character_id'], 100002);
      expect(jsonEquals(group1, originalGroups[1]), isTrue,
          reason: 'unselected group is exported verbatim including custom group keys');
      final List<String> exportedOrderIds = <String>[
        for (final Object? item in group0['order']! as List<Object?>)
          _asMap(item)['identifier']! as String,
      ];
      expect(exportedOrderIds, order);
      expect(exportedOrderIds, isNot(contains('roleUserBlock')));

      final List<Object?> promptMaps = exported['prompts']! as List<Object?>;
      expect(promptMaps, hasLength(imported.blocks.length),
          reason: 'unlisted block stays in prompts storage');
      final Map<String, Object?> jbMap = _asMap(promptMaps.firstWhere(
        (Object? item) => _asMap(item)['identifier'] == 'jailbreak',
      ));
      expect(jbMap['content'], 'MODIFIED JAILBREAK FOR {{char}}');
      expect(jbMap['custom_block_key'], 'jailbreak_custom_key');
      expect(_asMap(jbMap['block_extra_payload'])['keep'], isTrue);
      expect(_asMap(_asMap(jbMap['extensions'])['custom'])['x'], 1);
      expect(_asMap(jbMap['extensions'])['vendor_nested'], isNotNull);

      final Map<String, Object?> userDepthMap = _asMap(promptMaps.firstWhere(
        (Object? item) => _asMap(item)['identifier'] == 'depthUserNote',
      ));
      expect(userDepthMap['role'], 'user');
      expect(userDepthMap['injection_position'], 1);
      expect(userDepthMap['injection_depth'], 2);
      expect(userDepthMap['injection_order'], 3);
      expect(userDepthMap['prefill'], 'user-block-prefill');
      expect(userDepthMap['forked'], isTrue);

      for (final String key in <String>[
        'temperature',
        'top_p',
        'top_k',
        'frequency_penalty',
        'presence_penalty',
        'repetition_penalty',
        'openai_max_tokens',
        'max_context',
        'openai_max_context',
        'min_p',
        'top_a',
        'typical_p',
        'top_z',
        'custom_sampler_knob',
      ]) {
        expect(exported[key], originalRoot[key], reason: 'sampling key $key must survive');
      }

      expect(exported['prefill'], 'EDITED PREFILL');
      final Map<String, Object?> noteMap = _asMap(exported['authors_note']);
      expect(noteMap['content'], 'EDITED AUTHOR NOTE');
      expect(noteMap['depth'], 8);
      expect(noteMap['role'], 'system');
      expect(exported['authors_note_depth'], 8);

      final tavern.TavernPreset reparsed = tavern.parsePresetJson(exportedJson)!;
      final Preset round = presetFromTavern(reparsed, id: 'lossless-2', now: _now);
      expect(round.promptOrder, order);
      expect(round.promptOrderGroups, hasLength(2));
      expect(round.blocks.firstWhere((b) => b.identifier == 'jailbreak').content,
          'MODIFIED JAILBREAK FOR {{char}}');
      expect(round.blocks.firstWhere((b) => b.identifier == 'roleUserBlock').content,
          'Relative user-role block content.');
      expect(unlistedBlocksOf(round).map((b) => b.identifier), contains('roleUserBlock'));
      expect(round.prefill, 'EDITED PREFILL');
      expect(round.authorsNote, 'EDITED AUTHOR NOTE');
      expect(round.authorsNoteDepth, 8);
      expect(
          round.rawExtensions['custom_top_field'] ??
              _asMap(round.rawExtensions['__aster_raw_preset'])['custom_top_field'],
          isNotNull);
    });

    test('manual Preset without groups exports a selected group and keeps top custom fields', () {
      final Preset manual = Preset(
        id: 'manual-src',
        name: 'Manual',
        promptOrder: const <String>['a', 'b', 'chatHistory'],
        blocks: const <PresetBlock>[
          PresetBlock(identifier: 'a', name: 'A', content: 'a body', role: 'user'),
          PresetBlock(identifier: 'b', name: 'B', content: 'b body'),
          PresetBlock(identifier: 'chatHistory', name: 'History', marker: 'chatHistory'),
        ],
        prefill: 'PRE_FILL_PINNED',
        samplingJson: const <String, Object?>{'temperature': 0.42, 'top_k': 40},
        rawExtensions: const <String, Object?>{
          'custom_top_field': <String, Object?>{'keep': 'yes'},
        },
        createdAt: _now,
        updatedAt: _now,
      );
      final String exported = exportPresetToTavernJson(manual, characterId: '100001');
      final Preset round = presetFromTavern(
        tavern.parsePresetJson(exported)!,
        id: 'manual-dst',
      );
      expect(round.promptOrder, <String>['a', 'b', 'chatHistory']);
      expect(round.prefill, 'PRE_FILL_PINNED');
      expect(round.samplingJson['temperature'], 0.42);
      expect(round.samplingJson['top_k'], 40);
      expect(round.rawExtensions['custom_top_field'], isNotNull);
      expect(round.blocks.firstWhere((b) => b.identifier == 'a').role, 'user');
    });

    test('custom group map keys never duplicate groups on bridge export', () {
      final Map<String, Object?> g1 = <String, Object?>{
        'character_id': 11,
        'order': <Object?>[
          <String, Object?>{'identifier': 'main', 'enabled': true},
        ],
      };
      final Map<String, Object?> g2 = <String, Object?>{
        'character_id': 22,
        'order': <Object?>[
          <String, Object?>{'identifier': 'main', 'enabled': false},
        ],
      };
      final tavern.TavernPreset manualTavern = tavern.TavernPreset(
        name: 'manual groups',
        prompts: const <tavern.TavernPromptBlock>[
          tavern.TavernPromptBlock(identifier: 'main', name: 'Main', content: 'x'),
        ],
        promptOrderRawGroups: <Map<String, Object?>>[g1, g2],
        promptOrderGroups: <String, Object?>{'customAlpha': g1, 'customBeta': g2},
      );
      final Preset domain = presetFromTavern(manualTavern, id: 'custom-g', now: _now);
      expect(domain.promptOrderGroups.keys, <String>['customAlpha', 'customBeta']);
      final Map<String, Object?> out = _asMap(jsonDecode(exportPresetToTavernJson(domain)));
      expect(out['prompt_order'], hasLength(2));
      final List<Object?> groups = out['prompt_order']! as List<Object?>;
      expect(_asMap(groups[0])['character_id'], 11);
      expect(_asMap(groups[1])['character_id'], 22);
    });

    test('switchPromptOrderGroup updates order, switches and active group', () {
      final Preset preset = presetFromTavern(
        tavern.parsePresetJson(_fixtureText())!,
        id: 'switch-1',
        now: _now,
      );
      expect(preset.activePromptOrderCharacterId, '100001');
      final List<String> originalOrder = List<String>.of(preset.promptOrder);
      final Preset switched = switchPromptOrderGroup(preset, '100002');
      expect(switched.activePromptOrderCharacterId, '100002');
      expect(switched.promptOrder.first, 'main');
      expect(switched.promptOrder, isNot(contains('conditional')));
      expect(switched.blocks.firstWhere((b) => b.identifier == 'main').enabled, isFalse);
      expect(switched.blocks.firstWhere((b) => b.identifier == 'depthUserNote').enabled, isFalse);

      final String exported = exportPresetToTavernJson(switched);
      final Map<String, Object?> root = _asMap(jsonDecode(exported));
      final List<Object?> groups = root['prompt_order']! as List<Object?>;
      final List<Object?> group2Order = _asMap(groups[1])['order']! as List<Object?>;
      expect(group2Order, hasLength(switched.promptOrder.length));
      expect(_asMap(group2Order.first)['enabled'], isFalse);

      final Preset switchedBack = switchPromptOrderGroup(switched, '100001');
      expect(switchedBack.activePromptOrderCharacterId, '100001');
      expect(switchedBack.promptOrder, originalOrder);
      expect(switchedBack.blocks.firstWhere((b) => b.identifier == 'main').enabled, isTrue);
      expect(switchedBack.blocks.firstWhere((b) => b.identifier == 'conditional').enabled, isTrue);
    });
  });

  group('M2 preset DAO rules', () {
    test('defaultFor explicit -> story default -> global default -> null', () {
      final AppDatabase db = AppDatabase.inMemory();
      addTearDown(db.close);
      final PresetDao dao = PresetDao(db);

      expect(dao.defaultFor('s1'), isNull);
      dao.upsert(_preset('enabledOnly', enabled: true));
      expect(dao.defaultFor('s1'), isNull,
          reason: 'enabled non-default candidates must never be implicit fallback');

      dao.upsert(_preset('gDef', isDefault: true));
      dao.upsert(_preset('sDef', storyId: 's1', isDefault: true));
      dao.upsert(_preset('sCandidate', storyId: 's1'));
      dao.upsert(_preset('otherStory', storyId: 's2'));
      dao.upsert(_preset('gOff', enabled: false));

      expect(dao.defaultFor('s1')!.id, 'sDef');
      expect(dao.defaultFor('s2')!.id, 'gDef');
      expect(dao.defaultFor('s1', activePresetId: 'sCandidate')!.id, 'sCandidate');
      expect(dao.defaultFor('s1', activePresetId: 'gOff')!.id, 'gOff',
          reason: 'explicit selection works even when enabled=false and isDefault=false');
      expect(dao.defaultFor('s1', activePresetId: 'gDef')!.id, 'gDef');
      expect(dao.defaultFor('s1', activePresetId: 'otherStory')!.id, 'sDef',
          reason: 'another story override cannot be explicitly used out of scope');
      expect(dao.defaultFor('s1', activePresetId: 'missing-id')!.id, 'sDef');

      dao.resolveForStory('s1', const StorySettings(activePresetId: 'gOff'));
      expect(
        dao.resolveForStory('s1', const StorySettings(activePresetId: 'gOff'))!.id,
        'gOff',
      );

      // Disabled defaults are ignored; no fallback to candidates.first afterwards.
      dao.upsert(_preset('sDef', storyId: 's1', isDefault: true, enabled: false));
      expect(dao.defaultFor('s1')!.id, 'gDef');
      dao.upsert(_preset('gDef', isDefault: true, enabled: false));
      expect(dao.defaultFor('s1'), isNull);

      dao.upsert(_preset('sDef2', storyId: 's1', isDefault: true));
      dao.upsert(_preset('sDef3', storyId: 's1', isDefault: true));
      dao.setDefault('sDef2');
      expect(dao.byId('sDef2')!.isDefault, isTrue);
      expect(dao.byId('sDef3')!.isDefault, isFalse);
      expect(dao.byId('gDef')!.isDefault, isTrue, reason: 'setDefault is scope-local');
    });

    test('upsertWithRevision optimistic lock rejects stale writes', () {
      final AppDatabase db = AppDatabase.inMemory();
      addTearDown(db.close);
      final PresetDao dao = PresetDao(db);
      final Preset original = _preset('cas-1');
      dao.upsert(original);
      expect(dao.byId('cas-1')!.revision, 1);

      expect(
        dao.upsertWithRevision(original.copyWith(name: 'first edit'), expectedRevision: 1),
        isTrue,
      );
      expect(dao.byId('cas-1')!.revision, 2);
      expect(dao.byId('cas-1')!.name, 'first edit');

      expect(
        dao.upsertWithRevision(original.copyWith(name: 'stale write'), expectedRevision: 1),
        isFalse,
      );
      expect(dao.byId('cas-1')!.name, 'first edit');
      expect(dao.byId('cas-1')!.revision, 2);

      expect(dao.upsertWithRevision(_preset('new-cas'), expectedRevision: 3), isFalse);
      expect(dao.byId('new-cas'), isNull);
      expect(dao.upsertWithRevision(_preset('new-cas'), expectedRevision: 0), isTrue);
      expect(dao.byId('new-cas')!.revision, 1);
    });
  });

  group('M2 sampling bridge and StorySettings persistence', () {
    test('apply maps fields, extraBody, provenance, restore and JSON round-trip', () {
      final Preset preset = presetFromTavern(
        tavern.parsePresetJson(_fixtureText())!,
        id: 'sampling-preset',
        now: _now,
      );
      const StorySettings base = StorySettings(
        temperature: 0.4,
        topP: 0.5,
        extraBody: <String, Object?>{'custom_keep': 'untouched'},
      );
      final Map<String, ({Object? current, Object? recommended})> before =
          comparePresetSampling(base, preset);
      expect(before['temperature']!.current, 0.4);
      expect(before['temperature']!.recommended, closeTo(0.82, 1e-9));
      expect(before['top_k']!.recommended, 40);

      final StorySettings applied =
          applyPresetSamplingToSettings(base, preset, providerNameLabel: 'Local LLM');
      expect(applied.temperature, closeTo(0.82, 1e-9));
      expect(applied.topP, closeTo(0.91, 1e-9));
      expect(applied.frequencyPenalty, closeTo(0.15, 1e-9));
      expect(applied.presencePenalty, closeTo(-0.1, 1e-9));
      expect(applied.minP, closeTo(0.08, 1e-9));
      expect(applied.maxOutputTokens, 2048);
      expect(applied.maxContextTokens, 16384);
      expect(applied.extraBody['top_k'], 40);
      expect(applied.extraBody['repetition_penalty'], 1.18);
      expect(applied.extraBody['custom_keep'], 'untouched');
      expect(applied.samplingSourceLabel, 'preset:sampling-preset:${preset.name}');
      expect(applied.samplingPresetSnapshot['presetId'], 'sampling-preset');
      expect(applied.samplingPresetSnapshot['presetName'], preset.name);
      expect(_asMap(applied.samplingPresetSnapshot['values'])['top_k'], 40);

      final StorySettings roundTrip = StorySettings.fromJson(
        _asMap(jsonDecode(jsonEncode(applied.toJson()))),
      );
      expect(roundTrip.samplingSourceLabel, applied.samplingSourceLabel);
      expect(jsonEquals(roundTrip.samplingPresetSnapshot, applied.samplingPresetSnapshot), isTrue);
      expect(roundTrip.extraBody['top_k'], 40);

      // Manual edits are undone by applying the preset again (restore path).
      final StorySettings manuallyEdited = roundTrip.copyWith(
        temperature: 1.7,
        topP: 0.2,
        extraBody: <String, Object?>{'top_k': 3},
      );
      final StorySettings restored = applyPresetSamplingToSettings(manuallyEdited, preset);
      expect(restored.temperature, closeTo(0.82, 1e-9));
      expect(restored.topP, closeTo(0.91, 1e-9));
      expect(restored.extraBody['top_k'], 40);
      expect(restored.extraBody['repetition_penalty'], 1.18);

      final StorySettings cleared = restored.copyWith(clearSamplingSource: true);
      expect(cleared.samplingSourceLabel, isEmpty);
      expect(cleared.samplingPresetSnapshot, isEmpty);
      expect(StorySettings.fromJson(cleared.toJson()).samplingSourceLabel, isEmpty);

      final Preset extremes = Preset(
        id: 'extreme',
        name: 'extreme',
        samplingJson: const <String, Object?>{
          'temperature': 99,
          'top_p': -2,
          'min_p': 4,
          'max_tokens': 900000,
          'context_size': 10,
          'top_k': 12,
        },
        createdAt: _now,
        updatedAt: _now,
      );
      final StorySettings clamped = applyPresetSamplingToSettings(const StorySettings(), extremes);
      expect(clamped.temperature, 2.0);
      expect(clamped.topP, 0.0);
      expect(clamped.minP, 1.0);
      expect(clamped.maxOutputTokens, 32000);
      expect(clamped.maxContextTokens, 2000);
    });
  });

  group('M2 block list pure operations', () {
    test('reorder syncs promptOrder, unlisted append/remove and rename validation', () {
      final DateTime t = _now;
      PresetBlock block(String id, {bool enabled = true}) =>
          PresetBlock(identifier: id, name: id, content: id, enabled: enabled);
      final Preset base = Preset(
        id: 'ops',
        name: 'ops',
        blocks: <PresetBlock>[block('c'), block('a'), block('b'), block('d')],
        promptOrder: const <String>['a', 'b', 'c'],
        createdAt: t,
        updatedAt: t,
      );
      expect(orderedListedBlocks(base).map((b) => b.identifier), <String>['a', 'b', 'c']);
      expect(unlistedBlocksOf(base).map((b) => b.identifier), <String>['d']);

      // ReorderableListView convention: moving index 0 to drop slot 3 lands last.
      final Preset moved = reorderPresetBlocks(base, 0, 3);
      expect(moved.promptOrder, <String>['b', 'c', 'a']);
      expect(orderedListedBlocks(moved).map((b) => b.identifier), <String>['b', 'c', 'a']);
      expect(unlistedBlocksOf(moved).map((b) => b.identifier), <String>['d']);

      final Preset removed = removeBlockFromPromptOrder(moved, 'c');
      expect(removed.promptOrder, isNot(contains('c')));
      expect(unlistedBlocksOf(removed).map((b) => b.identifier), containsAll(<String>['c', 'd']));
      final Preset appended = appendBlockToPromptOrder(removed, 'c');
      expect(appended.promptOrder.last, 'c');
      expect(unlistedBlocksOf(appended).map((b) => b.identifier), isNot(contains('c')));

      expect(isPresetBlockIdentifierAvailable(base, '  '), isFalse);
      expect(isPresetBlockIdentifierAvailable(base, 'a'), isFalse);
      expect(isPresetBlockIdentifierAvailable(base, 'a', currentIdentifier: 'a'), isTrue);
      expect(isPresetBlockIdentifierAvailable(base, 'a_new'), isTrue);
      expect(
        () => renamePresetBlockIdentifier(base, oldIdentifier: 'a', newIdentifier: 'b'),
        throwsArgumentError,
      );
      final Preset renamed =
          renamePresetBlockIdentifier(base, oldIdentifier: 'a', newIdentifier: ' a_new ');
      expect(renamed.promptOrder, <String>['a_new', 'b', 'c']);
      expect(renamed.blocks.any((PresetBlock b) => b.identifier == 'a_new'), isTrue);
      expect(renamed.blocks.any((PresetBlock b) => b.identifier == 'a'), isFalse);
    });
  });
}
