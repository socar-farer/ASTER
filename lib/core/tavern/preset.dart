/// SillyTavern completion preset model and JSON codec.
///
/// Pure Dart: no Flutter imports, no extra dependencies. Presets are user
/// files, so parsing tolerates missing keys, unknown roles and stray types.
library;

import 'dart:convert';

/// One prompt block inside a preset.
class TavernPromptBlock {
  const TavernPromptBlock({
    this.identifier = '',
    this.name = '',
    this.content = '',
    this.role = 'system',
    this.enabled = true,
    this.depth = 4,
    this.systemPrompt = false,
    this.marker = false,
    this.injectionOrder = 0,
    this.injectionPosition = 0,
    this.prefill = '',
    this.forked = false,
    this.inPromptOrder = true,
    this.rawExtensions = const <String, Object?>{},
    this.raw = const <String, Object?>{},
  });

  /// Stable id used by `prompt_order` (e.g. `main`, `worldInfoAfter`).
  final String identifier;

  final String name;
  final String content;

  /// `system`, `user` or `assistant`.
  final String role;

  /// Effective switch for the selected `prompt_order` group when listed there.
  final bool enabled;

  /// SillyTavern's `injection_depth` (default 4).
  final int depth;

  final bool systemPrompt;

  /// Marker blocks (like `chatHistory`) carry no prompt content.
  final bool marker;

  final int injectionOrder;

  /// 0 = relative to `prompt_order`, 1 = in-chat (`inChat`) at [depth].
  final int injectionPosition;

  final String prefill;
  final bool forked;

  /// Whether this block appeared in the selected group's order list.
  final bool inPromptOrder;

  /// Unmodeled block fields (`extensions`, custom keys, nested maps), verbatim.
  final Map<String, Object?> rawExtensions;

  /// Original block object before modeled fields were read/overridden.
  final Map<String, Object?> raw;

  TavernPromptBlock copyWith({
    String? identifier,
    String? name,
    String? content,
    String? role,
    bool? enabled,
    int? depth,
    bool? systemPrompt,
    bool? marker,
    int? injectionOrder,
    int? injectionPosition,
    String? prefill,
    bool? forked,
    bool? inPromptOrder,
    Map<String, Object?>? rawExtensions,
    Map<String, Object?>? raw,
  }) =>
      TavernPromptBlock(
        identifier: identifier ?? this.identifier,
        name: name ?? this.name,
        content: content ?? this.content,
        role: role ?? this.role,
        enabled: enabled ?? this.enabled,
        depth: depth ?? this.depth,
        systemPrompt: systemPrompt ?? this.systemPrompt,
        marker: marker ?? this.marker,
        injectionOrder: injectionOrder ?? this.injectionOrder,
        injectionPosition: injectionPosition ?? this.injectionPosition,
        prefill: prefill ?? this.prefill,
        forked: forked ?? this.forked,
        inPromptOrder: inPromptOrder ?? this.inPromptOrder,
        rawExtensions: rawExtensions ?? this.rawExtensions,
        raw: raw ?? this.raw,
      );
}

/// A parsed completion preset, including lossless export metadata.
class TavernPreset {
  const TavernPreset({
    this.name = '',
    this.description = '',
    this.prompts = const <TavernPromptBlock>[],
    this.prefill = '',
    this.authorsNote = '',
    this.authorsNoteDepth = 4,
    this.authorsNoteRole = 'system',
    this.promptOrder = const <String>[],
    this.promptOrderEnabled = const <String, bool>{},
    this.promptOrderCharacterId,
    this.selectedPromptOrderGroupKey,
    this.promptOrderGroups = const <String, Object?>{},
    this.promptOrderRawGroups = const <Map<String, Object?>>[],
    this.promptOrderGroupKeys = const <String>[],
    this.samplingJson = const <String, Object?>{},
    this.rawExtensions = const <String, Object?>{},
    this.rawPrompts = const <Map<String, Object?>>[],
    this.raw = const <String, Object?>{},
  });

  final String name;
  final String description;

  /// Prompt blocks, ordered by the selected group's `prompt_order` followed by
  /// blocks not listed in that group (in their original order).
  final List<TavernPromptBlock> prompts;

  final String prefill;
  final String authorsNote;
  final int authorsNoteDepth;
  final String authorsNoteRole;

  /// Identifiers of the selected `prompt_order` group in order.
  final List<String> promptOrder;

  /// Per-identifier `enabled` flag from the selected group's order items.
  final Map<String, bool> promptOrderEnabled;

  /// Raw `character_id` string of the selected group, if the group had one.
  final String? promptOrderCharacterId;

  /// Stable key in [promptOrderGroups] for the selected group.
  final String? selectedPromptOrderGroupKey;

  /// Every group keyed by a stable non-colliding key; values are original maps.
  final Map<String, Object?> promptOrderGroups;

  /// All original groups in their original array order.
  final List<Map<String, Object?>> promptOrderRawGroups;

  /// Stable keys aligned with [promptOrderRawGroups].
  final List<String> promptOrderGroupKeys;

  final Map<String, Object?> samplingJson;

  /// Unmodeled top-level keys (custom metadata, `extensions`, etc.).
  final Map<String, Object?> rawExtensions;

  /// Original `prompts` array entries aligned with their source array.
  final List<Map<String, Object?>> rawPrompts;

  /// Complete original top-level JSON object.
  final Map<String, Object?> raw;
}

const Set<String> _modeledPromptKeys = <String>{
  'identifier',
  'id',
  'name',
  'content',
  'role',
  'enabled',
  'injection_depth',
  'depth',
  'injection_order',
  'injection_position',
  'position',
  'system_prompt',
  'marker',
  'forked',
  'prefill',
};

const Set<String> _coreTopKeys = <String>{
  'name',
  'description',
  'prompts',
  'prompt_order',
  'prefill',
  'authors_note',
  'authorsNote',
  'authors_note_depth',
  'authorsNoteDepth',
  'authors_note_role',
  'authorsNoteRole',
};

const Set<String> _samplingKeys = <String>{
  'temperature',
  'top_p',
  'top_k',
  'frequency_penalty',
  'presence_penalty',
  'repetition_penalty',
  'openai_max_tokens',
  'max_tokens',
  'max_context',
  'openai_max_context',
  'context_size',
  'min_p',
  'top_a',
  'typical_p',
  'tfs',
  'top_z',
  'eta_cutoff',
  'epsilon_cutoff',
  'mirostat',
  'mirostat_tau',
  'mirostat_eta',
  'dry_multiplier',
  'dry_base',
  'dry_allowed_length',
  'repetition_penalty_range',
  'repetition_penalty_slope',
  'encoder_repetition_penalty',
  'no_repeat_ngram_size',
  'seed',
};

/// Parses a preset JSON document.
///
/// All `prompt_order` groups are retained. The selected group's order overrides
/// listed blocks' `enabled` flags (SillyTavern's order list is the effective
/// switch list); unlisted blocks retain their original `enabled` value.
TavernPreset? parsePresetJson(
  String jsonText, {
  List<String>? warnings,
  String? preferredCharacterId,
}) {
  final Object? decoded = _decodeJson(jsonText);
  if (decoded is! Map) {
    warnings?.add('preset: JSON root is not an object');
    return null;
  }
  final Map<String, Object?> root = _stringMap(decoded);

  final List<Map<String, Object?>> rawPromptMaps = <Map<String, Object?>>[];
  final List<TavernPromptBlock> blocks = <TavernPromptBlock>[];
  final Object? rawPrompts = root['prompts'];
  if (rawPrompts is List) {
    for (final Object? raw in rawPrompts) {
      if (raw is! Map) {
        warnings?.add('preset: skipped a non-object prompt');
        continue;
      }
      final Map<String, Object?> map = _stringMap(raw);
      rawPromptMaps.add(_deepCopy(map) as Map<String, Object?>);
      final Map<String, Object?> ext = _stringMap(map['extensions']);
      blocks.add(
        TavernPromptBlock(
          identifier: _identifierOf(map['identifier'] ?? map['id']),
          name: _textOf(map['name']),
          content: _textOf(map['content']),
          role: _roleOf(map['role']),
          enabled: _boolOf(map['enabled']) ?? true,
          depth: _intOf(map['injection_depth'] ??
                  map['depth'] ??
                  ext['injection_depth'] ??
                  ext['depth']) ??
              4,
          systemPrompt: _boolOf(map['system_prompt']) ?? false,
          marker: _boolOf(map['marker']) ?? false,
          injectionOrder: _intOf(map['injection_order'] ?? ext['injection_order']) ?? 0,
          injectionPosition: _positionOf(map['injection_position'] ??
              map['position'] ??
              ext['injection_position'] ??
              ext['position']),
          prefill: _contentOf(map['prefill']),
          forked: _boolOf(map['forked']) ?? false,
          rawExtensions: <String, Object?>{
            for (final MapEntry<String, Object?> e in map.entries)
              if (!_modeledPromptKeys.contains(e.key)) e.key: _deepCopy(e.value),
          },
          raw: _deepCopy(map) as Map<String, Object?>,
        ),
      );
    }
  } else if (rawPrompts != null) {
    warnings?.add('preset: "prompts" is not a list');
  }

  final List<Map<String, Object?>> groups = _extractPromptOrderGroups(root['prompt_order']);
  final List<String> groupKeys = _groupKeysFor(groups);
  final Map<String, Object?> groupsByKey = <String, Object?>{
    for (int i = 0; i < groups.length; i++) groupKeys[i]: _deepCopy(groups[i]),
  };
  final int selectedIndex = _selectGroupIndex(groups, groupKeys, preferredCharacterId);

  final List<String> promptOrder = <String>[];
  final Map<String, bool> promptOrderEnabled = <String, bool>{};
  if (selectedIndex >= 0) {
    for (final Map<String, Object?> item in _orderItems(groups[selectedIndex]['order'])) {
      final String identifier = _identifierOf(item['identifier']);
      if (identifier.isEmpty || promptOrder.contains(identifier)) continue;
      promptOrder.add(identifier);
      promptOrderEnabled[identifier] = _boolOf(item['enabled']) ?? true;
    }
  }

  final List<TavernPromptBlock> orderedBlocks = <TavernPromptBlock>[];
  if (selectedIndex >= 0) {
    final Set<int> usedIndices = <int>{};
    for (final String identifier in promptOrder) {
      for (int i = 0; i < blocks.length; i++) {
        if (usedIndices.contains(i) || blocks[i].identifier != identifier) {
          continue;
        }
        usedIndices.add(i);
        orderedBlocks.add(blocks[i].copyWith(
          enabled: promptOrderEnabled[identifier] ?? blocks[i].enabled,
          inPromptOrder: true,
        ));
        break;
      }
    }
    for (int i = 0; i < blocks.length; i++) {
      if (!usedIndices.contains(i)) {
        orderedBlocks.add(blocks[i].copyWith(inPromptOrder: false));
      }
    }
  } else {
    orderedBlocks.addAll(blocks);
  }

  final Object? rawNote = root['authors_note'] ?? root['authorsNote'];
  final Map<String, Object?> noteObject = _stringMap(rawNote);
  final String authorsNote = rawNote is String ? rawNote : _contentOf(noteObject['content']);
  final int authorsNoteDepth = _intOf(
        noteObject['depth'] ?? root['authors_note_depth'] ?? root['authorsNoteDepth'],
      ) ??
      4;
  final String authorsNoteRole = _roleOrNull(noteObject['role']) ??
      _roleOrNull(root['authors_note_role'] ?? root['authorsNoteRole']) ??
      'system';

  final Map<String, Object?> sampling = <String, Object?>{};
  final Map<String, Object?> extensions = <String, Object?>{};
  for (final MapEntry<String, Object?> entry in root.entries) {
    if (_coreTopKeys.contains(entry.key)) continue;
    if (_samplingKeys.contains(entry.key)) {
      sampling[entry.key] = _deepCopy(entry.value);
    } else if (entry.value is num) {
      // Preserve numeric sampler extensions at their original top-level key.
      sampling[entry.key] = _deepCopy(entry.value);
    } else {
      extensions[entry.key] = _deepCopy(entry.value);
    }
  }

  return TavernPreset(
    name: _textOf(root['name']),
    description: _textOf(root['description']),
    prompts: orderedBlocks,
    prefill: _contentOf(root['prefill']),
    authorsNote: authorsNote,
    authorsNoteDepth: authorsNoteDepth,
    authorsNoteRole: authorsNoteRole,
    promptOrder: promptOrder,
    promptOrderEnabled: promptOrderEnabled,
    promptOrderCharacterId:
        selectedIndex >= 0 ? _characterIdString(groups[selectedIndex]['character_id']) : null,
    selectedPromptOrderGroupKey: selectedIndex >= 0 ? groupKeys[selectedIndex] : null,
    promptOrderGroups: groupsByKey,
    promptOrderRawGroups: <Map<String, Object?>>[
      for (final Map<String, Object?> group in groups) _deepCopy(group) as Map<String, Object?>,
    ],
    promptOrderGroupKeys: groupKeys,
    samplingJson: sampling,
    rawExtensions: extensions,
    rawPrompts: rawPromptMaps,
    raw: _deepCopy(root) as Map<String, Object?>,
  );
}

/// Serialises a preset back to SillyTavern's preset JSON without dropping
/// custom top-level keys, custom block keys, extra groups or extra samplers.
String exportPresetJson(TavernPreset preset) {
  return const JsonEncoder.withIndent('  ').convert(_exportMap(preset));
}

Map<String, Object?> _exportMap(TavernPreset preset) {
  final Map<String, Object?> out =
      preset.raw.isEmpty ? <String, Object?>{} : _deepCopy(preset.raw) as Map<String, Object?>;
  for (final MapEntry<String, Object?> e in preset.rawExtensions.entries) {
    if (e.key.startsWith('__aster_')) continue;
    out[e.key] = _deepCopy(e.value);
  }
  out['name'] = preset.name;
  out['description'] = preset.description;

  final List<Map<String, Object?>> sourcePromptMaps = preset.rawPrompts.isNotEmpty
      ? preset.rawPrompts
      : <Map<String, Object?>>[
          if (preset.raw['prompts'] is List)
            for (final Object? item in preset.raw['prompts']! as List)
              if (item is Map) _stringMap(item),
        ];
  final Set<int> usedRawPrompts = <int>{};
  final List<Object?> prompts = <Object?>[];
  for (int i = 0; i < preset.prompts.length; i++) {
    final TavernPromptBlock block = preset.prompts[i];
    int sourceIndex = -1;
    for (int j = 0; j < sourcePromptMaps.length; j++) {
      if (usedRawPrompts.contains(j)) continue;
      final String candidateId =
          _identifierOf(sourcePromptMaps[j]['identifier'] ?? sourcePromptMaps[j]['id']);
      if (candidateId == block.identifier) {
        sourceIndex = j;
        break;
      }
    }
    if (sourceIndex < 0 && i < sourcePromptMaps.length && !usedRawPrompts.contains(i)) {
      sourceIndex = i;
    }
    if (sourceIndex >= 0) usedRawPrompts.add(sourceIndex);
    final Map<String, Object?> map = sourceIndex >= 0
        ? _deepCopy(sourcePromptMaps[sourceIndex]) as Map<String, Object?>
        : <String, Object?>{};
    for (final MapEntry<String, Object?> e in block.rawExtensions.entries) {
      map[e.key] = _deepCopy(e.value);
    }
    map['identifier'] = block.identifier;
    map['name'] = block.name;
    map['content'] = block.content;
    map['role'] = block.role;
    map['enabled'] = block.enabled;
    map['injection_depth'] = block.depth;
    map['injection_order'] = block.injectionOrder;
    map['system_prompt'] = block.systemPrompt;
    map['marker'] = block.marker;
    if (block.injectionPosition != 0 ||
        map.containsKey('injection_position') ||
        map.containsKey('position')) {
      map['injection_position'] = block.injectionPosition;
    }
    if (map.containsKey('position')) {
      map['position'] = map['position'] == 'inChat' && block.injectionPosition == 1
          ? 'inChat'
          : block.injectionPosition;
    }
    if (block.prefill.isNotEmpty || map.containsKey('prefill')) {
      map['prefill'] = block.prefill;
    }
    if (block.forked || map.containsKey('forked')) {
      map['forked'] = block.forked;
    }
    prompts.add(map);
  }
  out['prompts'] = prompts;

  final Map<String, TavernPromptBlock> byIdentifier = <String, TavernPromptBlock>{
    for (final TavernPromptBlock b in preset.prompts) b.identifier: b,
  };
  final List<String> groupKeys = <String>[];
  final List<Map<String, Object?>> groups = <Map<String, Object?>>[];
  if (preset.promptOrderRawGroups.isNotEmpty) {
    final List<String> fallbackKeys = _groupKeysFor(preset.promptOrderRawGroups);
    for (int i = 0; i < preset.promptOrderRawGroups.length; i++) {
      final String key =
          i < preset.promptOrderGroupKeys.length && preset.promptOrderGroupKeys[i].isNotEmpty
              ? preset.promptOrderGroupKeys[i]
              : fallbackKeys[i];
      groupKeys.add(key);
      groups.add(_deepCopy(preset.promptOrderRawGroups[i]) as Map<String, Object?>);
    }
  }
  for (final MapEntry<String, Object?> entry in preset.promptOrderGroups.entries) {
    if (entry.value is! Map) continue;
    final Map<String, Object?> group = _stringMap(_deepCopy(entry.value));
    final int existing = groupKeys.indexOf(entry.key);
    if (existing >= 0) {
      groups[existing] = group;
    } else {
      groupKeys.add(entry.key);
      groups.add(group);
    }
  }
  if (groups.isEmpty) {
    final Map<String, Object?> single = <String, Object?>{};
    if (preset.promptOrderCharacterId != null && preset.promptOrderCharacterId!.isNotEmpty) {
      single['character_id'] = preset.promptOrderCharacterId;
    }
    groups.add(single);
    groupKeys.add(_groupKeysFor(groups).first);
  }

  int selectedGroup = -1;
  if (preset.selectedPromptOrderGroupKey != null) {
    selectedGroup = groupKeys.indexOf(preset.selectedPromptOrderGroupKey!);
    if (selectedGroup < 0) {
      for (int i = 0; i < groups.length; i++) {
        if (_characterIdString(groups[i]['character_id']) == preset.selectedPromptOrderGroupKey) {
          selectedGroup = i;
          break;
        }
      }
    }
  }
  if (selectedGroup < 0 && preset.promptOrderCharacterId != null) {
    for (int i = 0; i < groups.length; i++) {
      if (groupKeys[i] == preset.promptOrderCharacterId ||
          _characterIdString(groups[i]['character_id']) == preset.promptOrderCharacterId) {
        selectedGroup = i;
        break;
      }
    }
  }
  if (selectedGroup < 0) selectedGroup = 0;

  final List<String> activeIds = preset.promptOrder;
  groups[selectedGroup] = <String, Object?>{
    ...groups[selectedGroup],
    'order': <Object?>[
      for (final String id in activeIds)
        <String, Object?>{
          'identifier': id,
          'enabled': byIdentifier[id]?.enabled ?? preset.promptOrderEnabled[id] ?? true,
        },
    ],
  };
  out['prompt_order'] = groups;

  out['prefill'] = preset.prefill;

  if (preset.raw['authors_note'] is Map) {
    final Map<String, Object?> note = _stringMap(_deepCopy(preset.raw['authors_note']));
    note['content'] = preset.authorsNote;
    note['depth'] = preset.authorsNoteDepth;
    if (note.containsKey('role') || preset.authorsNoteRole != 'system') {
      note['role'] = preset.authorsNoteRole;
    }
    out['authors_note'] = note;
  } else {
    out['authors_note'] = preset.authorsNote;
  }
  out['authors_note_depth'] = preset.authorsNoteDepth;
  if (out.containsKey('authors_note_role') || preset.authorsNoteRole != 'system') {
    out['authors_note_role'] = preset.authorsNoteRole;
  }

  for (final MapEntry<String, Object?> entry in preset.samplingJson.entries) {
    if (entry.key.startsWith('__aster_')) continue;
    out[entry.key] = _deepCopy(entry.value);
  }
  out.removeWhere((String key, Object? value) => key.startsWith('__aster_'));
  return out;
}

List<Map<String, Object?>> _extractPromptOrderGroups(Object? rawOrder) {
  if (rawOrder is List) {
    final bool flatItems = rawOrder.isNotEmpty &&
        rawOrder.every((Object? e) =>
            (e is Map && e.containsKey('identifier') && !e.containsKey('order')) || e is String);
    if (flatItems) {
      return <Map<String, Object?>>[
        <String, Object?>{'order': _deepCopy(rawOrder)},
      ];
    }
    return <Map<String, Object?>>[
      for (final Object? item in rawOrder)
        if (item is Map) _stringMap(_deepCopy(item)),
    ];
  }
  if (rawOrder is Map) {
    final Map<String, Object?> map = _stringMap(rawOrder);
    if (map.containsKey('order')) {
      return <Map<String, Object?>>[
        _stringMap(_deepCopy(map)),
      ];
    }
    final List<Map<String, Object?>> result = <Map<String, Object?>>[];
    for (final MapEntry<String, Object?> entry in map.entries) {
      if (entry.value is Map) {
        final Map<String, Object?> group = _stringMap(_deepCopy(entry.value));
        group.putIfAbsent('character_id', () => entry.key);
        result.add(group);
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

List<String> _groupKeysFor(List<Map<String, Object?>> groups) {
  final Set<String> used = <String>{};
  final List<String> keys = <String>[];
  for (int i = 0; i < groups.length; i++) {
    final String? cid = _characterIdString(groups[i]['character_id']);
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

int _selectGroupIndex(
  List<Map<String, Object?>> groups,
  List<String> groupKeys,
  String? preferredCharacterId,
) {
  if (groups.isEmpty) return -1;
  final String? preferred = preferredCharacterId?.trim();
  if (preferred != null && preferred.isNotEmpty) {
    for (int i = 0; i < groups.length; i++) {
      if (_characterIdString(groups[i]['character_id']) == preferred || groupKeys[i] == preferred) {
        return i;
      }
    }
  }
  for (int i = 0; i < groups.length; i++) {
    final List<String> ids = <String>[
      for (final Map<String, Object?> item in _orderItems(groups[i]['order']))
        _identifierOf(item['identifier']),
    ];
    if (ids.contains('chatHistory') || ids.contains('main')) return i;
  }
  for (int i = 0; i < groups.length; i++) {
    if (_characterIdString(groups[i]['character_id']) == '100001') return i;
  }
  for (int i = 0; i < groups.length; i++) {
    if (_orderItems(groups[i]['order']).isNotEmpty) return i;
  }
  return 0;
}

/// Tolerates list-of-maps, list-of-strings and map-of-flags order formats.
List<Map<String, Object?>> _orderItems(Object? rawItems) {
  if (rawItems is List) {
    final List<Map<String, Object?>> result = <Map<String, Object?>>[];
    for (final Object? item in rawItems) {
      if (item is Map) {
        final String id = _identifierOf(item['identifier'] ?? item['id']);
        if (id.isEmpty) continue;
        result.add(<String, Object?>{
          'identifier': id,
          if (item.containsKey('enabled')) 'enabled': _boolOf(item['enabled']) ?? true,
        });
      } else {
        final String id = _identifierOf(item);
        if (id.isNotEmpty) result.add(<String, Object?>{'identifier': id});
      }
    }
    return result;
  }
  if (rawItems is Map) {
    final List<Map<String, Object?>> result = <Map<String, Object?>>[];
    for (final MapEntry<Object?, Object?> entry in rawItems.entries) {
      final String id = _identifierOf(entry.key);
      if (id.isEmpty) continue;
      final Object? value = entry.value;
      final bool? enabledFlag = value is Map ? (_boolOf(value['enabled']) ?? true) : _boolOf(value);
      result.add(<String, Object?>{
        'identifier': id,
        if (enabledFlag != null) 'enabled': enabledFlag,
      });
    }
    return result;
  }
  return const <Map<String, Object?>>[];
}

int _positionOf(Object? value) {
  if (value is num) return value.toInt();
  if (value is String) {
    final String text = value.trim();
    if (text.toLowerCase() == 'inchat') return 1;
    if (text.toLowerCase() == 'relative') return 0;
    return int.tryParse(text) ?? 0;
  }
  return 0;
}

String? _roleOrNull(Object? value) {
  if (value is! String) return null;
  final String role = value.trim().toLowerCase();
  if (role == 'system' || role == 'user' || role == 'assistant') return role;
  return null;
}

String _roleOf(Object? value) => _roleOrNull(value) ?? 'system';

String _identifierOf(Object? value) {
  if (value is String) return value.trim();
  if (value is num) return value.toString();
  return '';
}

String? _characterIdString(Object? value) {
  if (value is String) {
    final String trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
  if (value is num) return value.toString();
  return null;
}

String _textOf(Object? value) => value is String ? value : '';

String _contentOf(Object? value) {
  if (value is String) return value;
  if (value is Map) return _textOf(value['content']);
  return '';
}

Object? _decodeJson(String text) {
  final String trimmed = text.trim();
  if (trimmed.isEmpty) return null;
  try {
    return jsonDecode(trimmed);
  } on FormatException {
    return _decodeLenient(trimmed);
  }
}

Object? _decodeLenient(String text) {
  try {
    return jsonDecode(text.replaceAll(RegExp(r',\s*([}\]])'), r'$1'));
  } on FormatException {
    return null;
  }
}

Map<String, Object?> _stringMap(Object? value) => value is Map
    ? value.map((Object? k, Object? v) => MapEntry<String, Object?>('$k', v))
    : <String, Object?>{};

int? _intOf(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim());
  return null;
}

bool? _boolOf(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    final String text = value.trim().toLowerCase();
    if (text == 'true' || text == '1') return true;
    if (text == 'false' || text == '0') return false;
  }
  return null;
}

Object? _deepCopy(Object? value) {
  if (value is Map) {
    return _stringMap(value)
        .map((String k, Object? v) => MapEntry<String, Object?>(k, _deepCopy(v)));
  }
  if (value is List) return value.map<Object?>(_deepCopy).toList(growable: false);
  return value;
}
