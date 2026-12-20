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
  });

  /// Stable id used by `prompt_order` (e.g. `main`, `worldInfoAfter`).
  final String identifier;

  final String name;
  final String content;

  /// `system`, `user` or `assistant`.
  final String role;

  final bool enabled;

  /// SillyTavern's `injection_depth`.
  final int depth;

  final bool systemPrompt;

  /// Marker blocks (like `chatHistory`) carry no prompt content.
  final bool marker;

  TavernPromptBlock copyWith({bool? enabled}) => TavernPromptBlock(
        identifier: identifier,
        name: name,
        content: content,
        role: role,
        enabled: enabled ?? this.enabled,
        depth: depth,
        systemPrompt: systemPrompt,
        marker: marker,
      );
}

/// A parsed completion preset.
class TavernPreset {
  const TavernPreset({
    this.name = '',
    this.description = '',
    this.prompts = const <TavernPromptBlock>[],
    this.prefill = '',
    this.authorsNote = '',
    this.authorsNoteDepth = 4,
  });

  final String name;
  final String description;

  /// Prompt blocks, already ordered by `prompt_order` when that list exists.
  final List<TavernPromptBlock> prompts;

  final String prefill;
  final String authorsNote;
  final int authorsNoteDepth;
}

/// Parses a preset JSON document.
///
/// Returns null when the text is not a JSON object; malformed prompts are
/// skipped with a warning. The result is ordered by `prompt_order` when
/// present, because that list is the user's actual ordering.
TavernPreset? parsePresetJson(String jsonText, {List<String>? warnings}) {
  final Object? decoded = _decodeJson(jsonText);
  if (decoded is! Map<String, Object?>) {
    warnings?.add('preset: JSON root is not an object');
    return null;
  }

  final List<TavernPromptBlock> blocks = <TavernPromptBlock>[];
  final Object? rawPrompts = decoded['prompts'];
  if (rawPrompts is List<Object?>) {
    for (final Object? raw in rawPrompts) {
      if (raw is! Map<String, Object?>) {
        warnings?.add('preset: skipped a non-object prompt');
        continue;
      }
      blocks.add(
        TavernPromptBlock(
          identifier: _stringOf(raw['identifier']) ?? _stringOf(raw['id']) ?? '',
          name: _stringOf(raw['name']) ?? '',
          content: _stringOf(raw['content']) ?? '',
          role: _roleOf(raw['role']),
          enabled: _boolOf(raw['enabled']) ?? true,
          depth: _intOf(raw['injection_depth'] ?? raw['depth']) ?? 4,
          systemPrompt: _boolOf(raw['system_prompt']) ?? false,
          marker: _boolOf(raw['marker']) ?? false,
        ),
      );
    }
  } else if (rawPrompts != null) {
    warnings?.add('preset: "prompts" is not a list');
  }

  final String? note = _stringOf(decoded['authors_note'] ?? decoded['authorsNote']);
  final Map<String, Object?> noteObject = _mapOf(decoded['authors_note']);
  final String authorsNote = note ?? _stringOf(noteObject['content']) ?? '';
  final int authorsNoteDepth = _intOf(
        noteObject['depth'] ?? decoded['authors_note_depth'] ?? decoded['authorsNoteDepth'],
      ) ??
      4;

  return TavernPreset(
    name: _stringOf(decoded['name']) ?? '',
    description: _stringOf(decoded['description']) ?? '',
    prompts: _applyPromptOrder(blocks, decoded['prompt_order']),
    prefill: _stringOf(decoded['prefill']) ?? '',
    authorsNote: authorsNote,
    authorsNoteDepth: authorsNoteDepth,
  );
}

/// Serialises a preset back to SillyTavern's preset JSON.
///
/// `prompt_order` is emitted so the round trip keeps both ordering and the
/// per-block enabled flags (SillyTavern treats the order list as authoritative).
String exportPresetJson(TavernPreset preset) {
  final List<Object?> prompts = <Object?>[
    for (final TavernPromptBlock block in preset.prompts)
      <String, Object?>{
        'identifier': block.identifier,
        'name': block.name,
        'content': block.content,
        'role': block.role,
        'enabled': block.enabled,
        'injection_depth': block.depth,
        'system_prompt': block.systemPrompt,
        'marker': block.marker,
      },
  ];
  final List<Object?> order = <Object?>[
    for (final TavernPromptBlock block in preset.prompts)
      <String, Object?>{'identifier': block.identifier, 'enabled': block.enabled},
  ];
  return const JsonEncoder.withIndent('  ').convert(<String, Object?>{
    'name': preset.name,
    'description': preset.description,
    'prompts': prompts,
    'prompt_order': <Object?>[
      <String, Object?>{'order': order},
    ],
    'prefill': preset.prefill,
    'authors_note': preset.authorsNote,
    'authors_note_depth': preset.authorsNoteDepth,
  });
}

/// Reorders [blocks] by `prompt_order` and applies its enabled overrides.
///
/// Blocks missing from the order list keep their original order and flag; that
/// is how SillyTavern treats prompts the user hid from the order list.
List<TavernPromptBlock> _applyPromptOrder(List<TavernPromptBlock> blocks, Object? rawOrder) {
  if (rawOrder is! List<Object?>) return blocks;

  List<String>? order;
  Map<String, bool> flags = <String, bool>{};
  for (final Object? group in rawOrder) {
    if (group is! Map<String, Object?>) continue;
    final Object? rawItems = group['order'];
    if (rawItems is! List<Object?>) continue;
    final List<String> identifiers = <String>[];
    final Map<String, bool> groupFlags = <String, bool>{};
    for (final Object? item in rawItems) {
      if (item is! Map<String, Object?>) continue;
      final String? identifier = _stringOf(item['identifier']);
      if (identifier == null) continue;
      identifiers.add(identifier);
      final bool? enabled = _boolOf(item['enabled']);
      if (enabled != null) groupFlags[identifier] = enabled;
    }
    if (identifiers.isNotEmpty) {
      order = identifiers;
      flags = groupFlags;
    }
  }
  if (order == null) return blocks;

  final Map<String, TavernPromptBlock> byIdentifier = <String, TavernPromptBlock>{
    for (final TavernPromptBlock block in blocks) block.identifier: block,
  };
  final Set<String> used = <String>{};
  final List<TavernPromptBlock> ordered = <TavernPromptBlock>[];
  for (final String identifier in order) {
    final TavernPromptBlock? block = byIdentifier[identifier];
    if (block == null || !used.add(identifier)) continue;
    ordered.add(block.copyWith(enabled: flags[identifier]));
  }
  for (final TavernPromptBlock block in blocks) {
    if (used.add(block.identifier)) ordered.add(block);
  }
  return ordered;
}

String _roleOf(Object? value) {
  if (value is String) {
    final String role = value.trim().toLowerCase();
    if (role == 'system' || role == 'user' || role == 'assistant') return role;
  }
  return 'system';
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

Map<String, Object?> _mapOf(Object? value) =>
    value is Map<String, Object?> ? value : const <String, Object?>{};

String? _stringOf(Object? value) {
  if (value is String) {
    final String trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
  return null;
}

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
