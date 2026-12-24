/// Pure-Dart bridge between SillyTavern JSON presets, [Preset] rows and story
/// sampling settings. Contains no Flutter widget imports.
library;

import '../domain/preset.dart';
import '../domain/story.dart';
import '../tavern/preset.dart';

/// Internal [Preset.rawExtensions] key holding the original top-level skeleton.
const String rawPresetSkeletonKey = '__aster_raw_preset';

/// Internal [Preset.rawExtensions] key holding the author's note role.
const String authorsNoteRoleExtensionKey = '__aster_authors_note_role';

/// Built-in positional markers offered by the editor's marker insert menu.
/// `main` and `jailbreak` are text prompts, not positional markers.
const List<String> knownPresetMarkers = <String>[
  'worldInfoBefore',
  'charDescription',
  'charPersonality',
  'scenario',
  'worldInfoAfter',
  'dialogueExamples',
  'mesExamples',
  'personaDescription',
  'chatHistory',
];

/// Converts a parsed Tavern preset into the domain model without dropping groups,
/// unknown fields or raw export skeleton data.
Preset presetFromTavern(
  TavernPreset parsed, {
  required String id,
  String? storyId,
  String? fallbackName,
  DateTime? now,
  bool isDefault = false,
  String? preferredCharacterId,
}) {
  final Map<String, Object?> groupsMap = <String, Object?>{
    for (final MapEntry<String, Object?> entry in parsed.promptOrderGroups.entries)
      if (entry.value is Map) entry.key: _stringMap(_deepCopy(entry.value)),
  };
  if (groupsMap.isEmpty && parsed.promptOrderRawGroups.isNotEmpty) {
    final List<String> keys =
        parsed.promptOrderGroupKeys.length == parsed.promptOrderRawGroups.length
            ? parsed.promptOrderGroupKeys
            : _groupKeysForMaps(parsed.promptOrderRawGroups);
    for (int i = 0; i < parsed.promptOrderRawGroups.length; i++) {
      groupsMap[keys[i]] = _stringMap(_deepCopy(parsed.promptOrderRawGroups[i]));
    }
  }
  final List<String> groupKeys = groupsMap.keys.toList(growable: false);

  String? selectedGroupKey;
  if (preferredCharacterId != null && preferredCharacterId.trim().isNotEmpty) {
    final String wanted = preferredCharacterId.trim();
    for (final String key in groupKeys) {
      final Map<String, Object?> group = _stringMap(groupsMap[key]);
      if (key == wanted || _cidString(group['character_id']) == wanted) {
        selectedGroupKey = key;
        break;
      }
    }
  }
  selectedGroupKey ??= parsed.selectedPromptOrderGroupKey != null &&
          groupsMap.containsKey(parsed.selectedPromptOrderGroupKey)
      ? parsed.selectedPromptOrderGroupKey
      : null;
  if (selectedGroupKey == null && groupKeys.isNotEmpty) {
    selectedGroupKey = groupKeys.first;
  }

  final List<String> orderIds = <String>[];
  final Map<String, bool> orderFlags = <String, bool>{};
  if (selectedGroupKey != null && groupsMap.containsKey(selectedGroupKey)) {
    for (final _OrderItem item in _orderItems(_stringMap(groupsMap[selectedGroupKey])['order'])) {
      if (item.identifier.isEmpty || orderFlags.containsKey(item.identifier)) continue;
      orderIds.add(item.identifier);
      orderFlags[item.identifier] = item.enabled;
    }
  } else {
    for (final String identifier in parsed.promptOrder) {
      if (identifier.isEmpty || orderIds.contains(identifier)) continue;
      orderIds.add(identifier);
      orderFlags[identifier] = parsed.promptOrderEnabled[identifier] ?? true;
    }
  }

  final Map<String, List<int>> indicesById = <String, List<int>>{};
  final List<PresetBlock> allBlocks = <PresetBlock>[];
  for (int i = 0; i < parsed.prompts.length; i++) {
    final TavernPromptBlock b = parsed.prompts[i];
    final bool rawEnabled = _boolValue(b.raw['enabled']) ?? b.enabled;
    final bool effectiveEnabled = orderFlags[b.identifier] ?? rawEnabled;
    allBlocks.add(
      PresetBlock(
        identifier: b.identifier,
        name: b.name,
        content: b.content,
        role: b.role,
        enabled: effectiveEnabled,
        depth: b.depth,
        systemPrompt: b.systemPrompt,
        marker: b.marker ? (b.identifier.isNotEmpty ? b.identifier : b.name) : '',
        injectionOrder: b.injectionOrder,
        injectionPosition: b.injectionPosition,
        prefill: b.prefill,
        budgetProtected: null,
        forked: b.forked,
        rawExtensions: _stringMap(_deepCopy(b.rawExtensions)),
      ),
    );
    indicesById.putIfAbsent(b.identifier, () => <int>[]).add(i);
  }

  final Set<int> usedIndices = <int>{};
  final List<PresetBlock> orderedBlocks = <PresetBlock>[];
  for (final String identifier in orderIds) {
    final List<int>? candidates = indicesById[identifier];
    if (candidates == null) continue;
    for (final int index in candidates) {
      if (usedIndices.add(index)) {
        orderedBlocks.add(allBlocks[index]);
        break;
      }
    }
  }
  for (int i = 0; i < allBlocks.length; i++) {
    if (!usedIndices.contains(i)) orderedBlocks.add(allBlocks[i]);
  }

  final Map<String, Object?> rawExtensions = _stringMap(_deepCopy(parsed.rawExtensions));
  if (parsed.raw.isNotEmpty) {
    rawExtensions[rawPresetSkeletonKey] = _deepCopy(parsed.raw);
  }
  rawExtensions[authorsNoteRoleExtensionKey] = parsed.authorsNoteRole;

  final String cleanName = parsed.name.trim();
  final String fallback = fallbackName?.trim() ?? '';
  final DateTime timestamp = now ?? DateTime.now().toUtc();

  return Preset(
    id: id,
    storyId: storyId,
    name: cleanName.isNotEmpty ? cleanName : (fallback.isNotEmpty ? fallback : 'Preset'),
    description: parsed.description,
    blocks: orderedBlocks,
    prefill: parsed.prefill,
    authorsNote: parsed.authorsNote,
    authorsNoteDepth: parsed.authorsNoteDepth,
    isDefault: isDefault,
    promptOrder: orderIds,
    promptOrderGroups: groupsMap,
    samplingJson: _stringMap(_deepCopy(parsed.samplingJson)),
    rawExtensions: rawExtensions,
    source: 'tavern_import',
    createdAt: timestamp,
    updatedAt: timestamp,
  ).withActivePromptOrderCharacterId(selectedGroupKey);
}

/// Exports [preset] as SillyTavern JSON. The current group's `order` uses
/// [Preset.promptOrder] and each block's `enabled` flag; other groups are kept.
String exportPresetToTavernJson(Preset preset, {String? characterId}) {
  final Map<String, Object?> skeleton = preset.rawExtensions[rawPresetSkeletonKey] is Map
      ? _stringMap(_deepCopy(preset.rawExtensions[rawPresetSkeletonKey]))
      : <String, Object?>{};
  final Map<String, Object?> rawExtensions = <String, Object?>{};
  for (final MapEntry<String, Object?> entry in preset.rawExtensions.entries) {
    if (!entry.key.startsWith('__aster_')) {
      rawExtensions[entry.key] = _deepCopy(entry.value);
    }
  }

  final Map<String, Object?> groupsMap = <String, Object?>{
    for (final MapEntry<String, Object?> entry in preset.promptOrderGroups.entries)
      if (entry.value is Map) entry.key: _stringMap(_deepCopy(entry.value)),
  };
  if (groupsMap.isEmpty && skeleton.containsKey('prompt_order')) {
    final List<Map<String, Object?>> skeletonGroups = _groupsFromRawOrder(skeleton['prompt_order']);
    final List<String> skeletonKeys = _groupKeysForMaps(skeletonGroups);
    for (int i = 0; i < skeletonGroups.length; i++) {
      groupsMap[skeletonKeys[i]] = skeletonGroups[i];
    }
  }
  final List<String> keys = groupsMap.keys.toList(growable: false);
  final List<Map<String, Object?>> groups = <Map<String, Object?>>[
    for (final String key in keys) _stringMap(groupsMap[key]),
  ];

  String? selectedKey;
  final String? requested = characterId?.trim();
  if (requested != null && requested.isNotEmpty) {
    selectedKey = _matchGroupKey(groups, keys, requested);
  }
  if (selectedKey == null) {
    final String? active = preset.activePromptOrderCharacterId;
    if (active != null && active.isNotEmpty) {
      selectedKey = _matchGroupKey(groups, keys, active);
    }
  }
  selectedKey ??= keys.isNotEmpty ? keys.first : null;

  final List<Map<String, Object?>> rawPrompts = <Map<String, Object?>>[
    if (skeleton['prompts'] is List)
      for (final Object? item in skeleton['prompts']! as List)
        if (item is Map) _stringMap(_deepCopy(item)),
  ];

  final String? selectedCid =
      selectedKey == null ? null : _cidString(_stringMap(groupsMap[selectedKey])['character_id']);
  final String authorsNoteRole = (preset.rawExtensions[authorsNoteRoleExtensionKey] as String?) ??
      (skeleton['authors_note'] is Map
          ? (_stringMap(skeleton['authors_note'])['role'] as String? ?? 'system')
          : 'system');

  final TavernPreset exportModel = TavernPreset(
    name: preset.name,
    description: preset.description,
    prompts: <TavernPromptBlock>[
      for (final PresetBlock b in preset.blocks)
        TavernPromptBlock(
          identifier: b.identifier,
          name: b.name,
          content: b.content,
          role: b.role,
          enabled: b.enabled,
          depth: b.depth,
          systemPrompt: b.systemPrompt,
          marker: b.isMarker,
          injectionOrder: b.injectionOrder,
          injectionPosition: b.injectionPosition,
          prefill: b.prefill,
          forked: b.forked,
          rawExtensions: b.rawExtensions,
        ),
    ],
    prefill: preset.prefill,
    authorsNote: preset.authorsNote,
    authorsNoteDepth: preset.authorsNoteDepth,
    authorsNoteRole: authorsNoteRole,
    promptOrder: List<String>.of(preset.promptOrder),
    promptOrderEnabled: <String, bool>{
      for (final PresetBlock b in preset.blocks) b.identifier: b.enabled,
    },
    promptOrderCharacterId: selectedCid ?? selectedKey,
    selectedPromptOrderGroupKey: selectedKey,
    promptOrderGroups: groupsMap,
    promptOrderRawGroups: groups,
    promptOrderGroupKeys: keys,
    samplingJson: _stringMap(_deepCopy(preset.samplingJson)),
    rawExtensions: rawExtensions,
    rawPrompts: rawPrompts,
    raw: skeleton,
  );
  return exportPresetJson(exportModel);
}

String? _matchGroupKey(
  List<Map<String, Object?>> groups,
  List<String> keys,
  String wanted,
) {
  for (int i = 0; i < keys.length; i++) {
    if (keys[i] == wanted) return keys[i];
  }
  for (int i = 0; i < groups.length; i++) {
    if (_cidString(groups[i]['character_id']) == wanted) return keys[i];
  }
  return null;
}

/// Switches the active order group, updates block switches from that group's
/// order items, and records its group key in [Preset.activePromptOrderCharacterId].
Preset switchPromptOrderGroup(Preset preset, String groupKey) {
  String? resolvedKey = preset.promptOrderGroups.containsKey(groupKey) ? groupKey : null;
  resolvedKey ??= () {
    for (final MapEntry<String, Object?> entry in preset.promptOrderGroups.entries) {
      if (entry.value is Map && _cidString(_stringMap(entry.value)['character_id']) == groupKey) {
        return entry.key;
      }
    }
    return null;
  }();
  if (resolvedKey == null) return preset;
  final Map<String, Object?> group = _stringMap(preset.promptOrderGroups[resolvedKey]);
  final List<_OrderItem> items = _orderItems(group['order']);
  final List<String> orderIds = <String>[];
  final Map<String, bool> flags = <String, bool>{};
  for (final _OrderItem item in items) {
    if (item.identifier.isEmpty || flags.containsKey(item.identifier)) continue;
    orderIds.add(item.identifier);
    flags[item.identifier] = item.enabled;
  }
  final List<PresetBlock> blocks = <PresetBlock>[
    for (final PresetBlock b in preset.blocks)
      flags.containsKey(b.identifier) ? b.copyWith(enabled: flags[b.identifier]) : b,
  ];
  return preset
      .copyWith(blocks: blocks, promptOrder: orderIds)
      .withActivePromptOrderCharacterId(resolvedKey);
}

/// Blocks in their effective prompt-order sequence (blocks order when
/// `promptOrder` is empty, matching `PresetPromptPlan`).
List<PresetBlock> orderedListedBlocks(Preset preset) {
  if (preset.promptOrder.isEmpty) return List<PresetBlock>.of(preset.blocks);
  final Map<String, PresetBlock> byId = <String, PresetBlock>{
    for (final PresetBlock b in preset.blocks) b.identifier: b,
  };
  final Set<String> used = <String>{};
  return <PresetBlock>[
    for (final String id in preset.promptOrder)
      if (byId[id] != null && used.add(id)) byId[id]!,
  ];
}

/// Stored blocks intentionally absent from `prompt_order` (not injected).
List<PresetBlock> unlistedBlocksOf(Preset preset) {
  if (preset.promptOrder.isEmpty) return const <PresetBlock>[];
  final Set<String> listed = preset.promptOrder.toSet();
  return <PresetBlock>[
    for (final PresetBlock b in preset.blocks)
      if (!listed.contains(b.identifier)) b,
  ];
}

/// Reorders listed blocks using Flutter's `ReorderableListView.onReorder`
/// index convention and keeps both `promptOrder` and listed `blocks` aligned.
Preset reorderPresetBlocks(Preset preset, int oldIndex, int newIndex) {
  final List<PresetBlock> listed = orderedListedBlocks(preset);
  if (oldIndex < 0 || oldIndex >= listed.length || newIndex < 0 || newIndex > listed.length) {
    return preset;
  }
  if (newIndex == oldIndex || newIndex == oldIndex + 1) return preset;
  int target = newIndex > oldIndex ? newIndex - 1 : newIndex;
  final PresetBlock moved = listed.removeAt(oldIndex);
  if (target > listed.length) target = listed.length;
  listed.insert(target, moved);
  final List<PresetBlock> blocks = <PresetBlock>[
    ...listed,
    ...unlistedBlocksOf(preset),
  ];
  if (preset.promptOrder.isEmpty) {
    return preset.copyWith(blocks: blocks);
  }
  final List<String> orderIds = <String>[
    for (final PresetBlock b in listed) b.identifier,
  ];
  // Retain dangling group entries rather than silently deleting imported data.
  for (final String id in preset.promptOrder) {
    if (!orderIds.contains(id) && preset.blocks.every((PresetBlock b) => b.identifier != id)) {
      orderIds.add(id);
    }
  }
  return preset.copyWith(promptOrder: orderIds, blocks: blocks);
}

/// Moves a listed block by [delta] positions (positive moves down).
Preset movePresetBlock(Preset preset, String identifier, int delta) {
  final List<PresetBlock> listed = orderedListedBlocks(preset);
  final int index = listed.indexWhere((PresetBlock b) => b.identifier == identifier);
  if (index < 0 || delta == 0) return preset;
  final int target = (index + delta).clamp(0, listed.length - 1);
  if (target == index) return preset;
  return reorderPresetBlocks(preset, index, target > index ? target + 1 : target);
}

Preset appendBlockToPromptOrder(Preset preset, String identifier) {
  final String id = identifier.trim();
  if (id.isEmpty || preset.blocks.every((PresetBlock b) => b.identifier != id)) {
    return preset;
  }
  if (preset.promptOrder.isEmpty || preset.promptOrder.contains(id)) return preset;
  return preset.copyWith(promptOrder: <String>[...preset.promptOrder, id]);
}

/// Alias with verb-first naming for callers.
Preset addBlockToPromptOrder(Preset preset, String identifier) =>
    appendBlockToPromptOrder(preset, identifier);

Preset removeBlockFromPromptOrder(Preset preset, String identifier) {
  final String id = identifier.trim();
  final List<String> current = preset.promptOrder.isEmpty
      ? <String>[for (final PresetBlock b in preset.blocks) b.identifier]
      : preset.promptOrder;
  final List<String> next = <String>[
    for (final String item in current)
      if (item != id) item,
  ];
  if (next.length == current.length) return preset;
  return preset.copyWith(promptOrder: next);
}

/// Alias with short verb-first naming for callers.
Preset removeFromPromptOrder(Preset preset, String identifier) =>
    removeBlockFromPromptOrder(preset, identifier);

/// Whether [identifier] is non-empty and unique within [preset].
bool isPresetBlockIdentifierAvailable(
  Preset preset,
  String identifier, {
  String? currentIdentifier,
}) {
  final String id = identifier.trim();
  if (id.isEmpty) return false;
  if (currentIdentifier != null && id == currentIdentifier) return true;
  return preset.blocks.every((PresetBlock b) => b.identifier != id);
}

/// Renames a block identifier and updates every `promptOrder` reference.
/// Throws [ArgumentError] for blank or conflicting identifiers.
Preset renamePresetBlockIdentifier(
  Preset preset, {
  required String oldIdentifier,
  required String newIdentifier,
}) {
  final String nextId = newIdentifier.trim();
  if (!isPresetBlockIdentifierAvailable(preset, nextId, currentIdentifier: oldIdentifier)) {
    throw ArgumentError.value(
        newIdentifier, 'newIdentifier', 'Blank or duplicate block identifier');
  }
  if (nextId == oldIdentifier) return preset;
  final List<PresetBlock> blocks = <PresetBlock>[
    for (final PresetBlock b in preset.blocks)
      b.identifier == oldIdentifier ? b.copyWith(identifier: nextId) : b,
  ];
  final List<String> order = <String>[
    for (final String id in preset.promptOrder) id == oldIdentifier ? nextId : id,
  ];
  return preset.copyWith(blocks: blocks, promptOrder: order);
}

/// Applies preset sampling knobs to [settings] and records provenance.
///
/// `top_k` and `repetition_penalty` go into `extraBody` so OpenAI-compatible
/// requests forward them verbatim. Re-applying the same preset restores values
/// after manual edits.
StorySettings applyPresetSamplingToSettings(
  StorySettings settings,
  Preset preset, {
  String? providerNameLabel,
}) {
  final Map<String, Object?> sampling = preset.samplingJson;
  final double? temperature = _doubleValue(sampling['temperature']);
  final double? topP = _doubleValue(sampling['top_p']);
  final double? frequencyPenalty = _doubleValue(sampling['frequency_penalty']);
  final double? presencePenalty = _doubleValue(sampling['presence_penalty']);
  final double? minP = _doubleValue(sampling['min_p']);

  final num? maxTokens = _numValue(sampling['max_tokens'] ?? sampling['openai_max_tokens']);
  final num? contextTokens = _numValue(
    sampling['context_size'] ?? sampling['openai_max_context'] ?? sampling['max_context'],
  );

  final Map<String, Object?> extraBody = <String, Object?>{...settings.extraBody};
  if (sampling['top_k'] is num) extraBody['top_k'] = sampling['top_k'];
  if (sampling['repetition_penalty'] is num) {
    extraBody['repetition_penalty'] = sampling['repetition_penalty'];
  }

  final String label = 'preset:${preset.id}:${preset.name}';
  final Map<String, Object?> values = <String, Object?>{
    for (final MapEntry<String, Object?> e in sampling.entries)
      if (!e.key.startsWith('__aster_')) e.key: _deepCopy(e.value),
  };

  return settings.copyWith(
    temperature: temperature?.clamp(0.0, 2.0).toDouble(),
    topP: topP?.clamp(0.0, 1.0).toDouble(),
    frequencyPenalty: frequencyPenalty?.clamp(-2.0, 2.0).toDouble(),
    presencePenalty: presencePenalty?.clamp(-2.0, 2.0).toDouble(),
    minP: minP?.clamp(0.0, 1.0).toDouble(),
    maxOutputTokens: maxTokens?.toInt().clamp(16, 32000),
    maxContextTokens: contextTokens?.toInt().clamp(2000, 200000),
    extraBody: extraBody,
    samplingSourceLabel: label,
    samplingPresetSnapshot: <String, Object?>{
      'presetId': preset.id,
      'presetName': preset.name,
      'label': label,
      if (providerNameLabel != null && providerNameLabel.isNotEmpty)
        'providerName': providerNameLabel,
      'values': values,
    },
  );
}

/// Recommendation comparison for every sampling field present in [preset].
/// Equal values are included as well so callers can render a full table and
/// highlight entries where `current != recommended`.
Map<String, ({Object? current, Object? recommended})> comparePresetSampling(
  StorySettings settings,
  Preset preset,
) {
  final StorySettings applied = applyPresetSamplingToSettings(settings, preset);
  final Map<String, Object?> s = preset.samplingJson;
  final Map<String, ({Object? current, Object? recommended})> out =
      <String, ({Object? current, Object? recommended})>{};

  void put(String key, bool present, Object? current, Object? recommended) {
    if (present) out[key] = (current: current, recommended: recommended);
  }

  put('temperature', _numValue(s['temperature']) != null, settings.temperature,
      applied.temperature);
  put('topP', _numValue(s['top_p']) != null, settings.topP, applied.topP);
  put(
    'frequencyPenalty',
    _numValue(s['frequency_penalty']) != null,
    settings.frequencyPenalty,
    applied.frequencyPenalty,
  );
  put(
    'presencePenalty',
    _numValue(s['presence_penalty']) != null,
    settings.presencePenalty,
    applied.presencePenalty,
  );
  put('minP', _numValue(s['min_p']) != null, settings.minP, applied.minP);
  put(
    'maxOutputTokens',
    _numValue(s['max_tokens'] ?? s['openai_max_tokens']) != null,
    settings.maxOutputTokens,
    applied.maxOutputTokens,
  );
  put(
    'maxContextTokens',
    _numValue(s['context_size'] ?? s['openai_max_context'] ?? s['max_context']) != null,
    settings.maxContextTokens,
    applied.maxContextTokens,
  );
  put(
    'top_k',
    s['top_k'] is num,
    settings.extraBody['top_k'],
    applied.extraBody['top_k'],
  );
  put(
    'repetition_penalty',
    s['repetition_penalty'] is num,
    settings.extraBody['repetition_penalty'],
    applied.extraBody['repetition_penalty'],
  );
  return out;
}

class _OrderItem {
  const _OrderItem(this.identifier, this.enabled);

  final String identifier;
  final bool enabled;
}

List<_OrderItem> _orderItems(Object? raw) {
  final List<_OrderItem> result = <_OrderItem>[];
  if (raw is List) {
    for (final Object? item in raw) {
      if (item is Map) {
        final String id = _idString(item['identifier'] ?? item['id']);
        if (id.isEmpty) continue;
        result.add(_OrderItem(id, _boolValue(item['enabled']) ?? true));
      } else {
        final String id = _idString(item);
        if (id.isNotEmpty) result.add(_OrderItem(id, true));
      }
    }
  } else if (raw is Map) {
    for (final MapEntry<Object?, Object?> entry in raw.entries) {
      final String id = _idString(entry.key);
      if (id.isEmpty) continue;
      final Object? value = entry.value;
      bool enabled = true;
      if (value is Map) {
        enabled = _boolValue(value['enabled']) ?? true;
      } else if (_boolValue(value) != null) {
        enabled = _boolValue(value)!;
      }
      result.add(_OrderItem(id, enabled));
    }
  }
  return result;
}

List<Map<String, Object?>> _groupsFromRawOrder(Object? rawOrder) {
  if (rawOrder is List) {
    return <Map<String, Object?>>[
      for (final Object? item in rawOrder)
        if (item is Map) _stringMap(_deepCopy(item)),
    ];
  }
  if (rawOrder is Map) {
    final Map<String, Object?> map = _stringMap(rawOrder);
    if (map.containsKey('order')) return <Map<String, Object?>>[map];
    final List<Map<String, Object?>> result = <Map<String, Object?>>[];
    for (final MapEntry<String, Object?> entry in map.entries) {
      if (entry.value is Map) {
        result.add(<String, Object?>{
          'character_id': entry.key,
          ..._stringMap(_deepCopy(entry.value)),
        });
      } else if (entry.value is List) {
        result.add(<String, Object?>{
          'character_id': entry.key,
          'order': _deepCopy(entry.value),
        });
      }
    }
    return result;
  }
  return const <Map<String, Object?>>[];
}

List<String> _groupKeysForMaps(List<Map<String, Object?>> groups) {
  final Set<String> used = <String>{};
  final List<String> keys = <String>[];
  for (int i = 0; i < groups.length; i++) {
    final String? cid = _cidString(groups[i]['character_id']);
    String key = cid != null && cid.isNotEmpty ? cid : 'group_$i';
    if (used.contains(key)) {
      key = 'group_$i';
      int suffix = 2;
      while (used.contains(key)) {
        key = 'group_${i}_$suffix';
        suffix++;
      }
    }
    used.add(key);
    keys.add(key);
  }
  return keys;
}

String _idString(Object? value) {
  if (value is String) return value.trim();
  if (value is num) return value.toString();
  return '';
}

String? _cidString(Object? value) {
  final String id = _idString(value);
  return id.isEmpty ? null : id;
}

bool? _boolValue(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    final String text = value.trim().toLowerCase();
    if (text == 'true' || text == '1') return true;
    if (text == 'false' || text == '0') return false;
  }
  return null;
}

num? _numValue(Object? value) {
  if (value is num) return value;
  if (value is String) return num.tryParse(value.trim());
  return null;
}

double? _doubleValue(Object? value) => _numValue(value)?.toDouble();

Map<String, Object?> _stringMap(Object? value) => value is Map
    ? value.map((Object? k, Object? v) => MapEntry<String, Object?>('$k', v))
    : <String, Object?>{};

Object? _deepCopy(Object? value) {
  if (value is Map) {
    return _stringMap(value)
        .map((String k, Object? v) => MapEntry<String, Object?>(k, _deepCopy(v)));
  }
  if (value is List) return value.map<Object?>(_deepCopy).toList(growable: false);
  return value;
}
