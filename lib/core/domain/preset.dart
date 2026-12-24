import 'dart:convert';

import '../json_x.dart';
import 'common.dart';

/// One instruction block of a prompt preset.
///
/// The vocabulary mirrors SillyTavern so an imported preset keeps its meaning:
/// [identifier] is the stable machine key, [name] is what the editor shows, and
/// a block with [marker] set is a placeholder position (chat history, world info)
/// rather than free text.
class PresetBlock {
  const PresetBlock({
    required this.identifier,
    required this.name,
    this.content = '',
    this.role = 'system',
    this.enabled = true,
    this.depth = 0,
    this.systemPrompt = false,
    this.marker = '',
    this.injectionOrder = 0,
    this.injectionPosition = 0,
    this.prefill = '',
    this.budgetProtected,
    this.forked = false,
    this.rawExtensions = const <String, Object?>{},
  });

  final String identifier;
  final String name;
  final String content;

  /// `system`, `user` or `assistant`.
  final String role;

  final bool enabled;

  /// Injection depth for this block when [injectionPosition] is 1 (in-chat).
  final int depth;

  /// SillyTavern `injection_order` (lower goes first at the same depth).
  final int injectionOrder;

  /// SillyTavern `injection_position`: 0 = relative (`prompt_order`), 1 = in-chat depth.
  final int injectionPosition;

  final bool systemPrompt;

  /// Placeholder name (`chatHistory`, `worldInfoBefore`, …) or empty for text.
  final String marker;

  /// Block-level assistant prefill contributed to the preset prefill.
  final String prefill;

  /// Explicit budget-protection override; null uses identifier defaults.
  final bool? budgetProtected;

  final bool forked;

  /// Unmodeled per-block keys preserved verbatim for lossless export.
  final Map<String, Object?> rawExtensions;

  bool get isMarker => marker.isNotEmpty;
  bool get atDepth => injectionPosition == 1;

  bool get effectiveBudgetProtected =>
      budgetProtected ?? (identifier == 'main' || identifier == 'jailbreak');

  PresetBlock copyWith({
    String? identifier,
    String? name,
    String? content,
    String? role,
    bool? enabled,
    int? depth,
    bool? systemPrompt,
    String? marker,
    int? injectionOrder,
    int? injectionPosition,
    String? prefill,
    bool? budgetProtected,
    bool clearBudgetProtected = false,
    bool? forked,
    Map<String, Object?>? rawExtensions,
  }) {
    return PresetBlock(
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
      budgetProtected: clearBudgetProtected ? null : (budgetProtected ?? this.budgetProtected),
      forked: forked ?? this.forked,
      rawExtensions: rawExtensions ?? this.rawExtensions,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'identifier': identifier,
        'name': name,
        'content': content,
        'role': role,
        'enabled': enabled,
        'depth': depth,
        'systemPrompt': systemPrompt,
        'marker': marker,
        'injectionOrder': injectionOrder,
        'injectionPosition': injectionPosition,
        'prefill': prefill,
        'budgetProtected': budgetProtected,
        'forked': forked,
        'rawExtensions': rawExtensions,
      };

  static PresetBlock fromJson(Map<String, Object?> json) => PresetBlock(
        identifier: asString(json['identifier'] ?? json['identifier_']),
        name: asString(json['name']),
        content: asString(json['content']),
        role: asString(json['role'], 'system'),
        enabled: asBool(json['enabled'], true),
        depth: asInt(json['depth']),
        systemPrompt: asBool(json['systemPrompt']),
        marker: asString(json['marker']),
        injectionOrder: asInt(json['injectionOrder']),
        injectionPosition: asInt(json['injectionPosition']),
        prefill: asString(json['prefill']),
        budgetProtected: json['budgetProtected'] is bool ? json['budgetProtected']! as bool : null,
        forked: asBool(json['forked']),
        rawExtensions: _rawMap(json['rawExtensions']),
      );

  static Map<String, Object?> _rawMap(Object? value) {
    if (value is! Map) return const <String, Object?>{};
    return value.map((Object? k, Object? v) => MapEntry<String, Object?>('$k', v));
  }
}

/// A named prompt preset: the ordered blocks plus the trailing knobs.
class Preset {
  const Preset({
    required this.id,
    required this.name,
    this.storyId,
    this.description = '',
    this.blocks = const <PresetBlock>[],
    this.prefill = '',
    this.authorsNote = '',
    this.authorsNoteDepth = 4,
    this.enabled = true,
    this.isDefault = false,
    this.promptOrder = const <String>[],
    this.promptOrderGroups = const <String, Object?>{},
    this.samplingJson = const <String, Object?>{},
    this.rawExtensions = const <String, Object?>{},
    this.source = 'manual',
    this.revision = 1,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;

  /// Null means a library preset usable by every story.
  final String? storyId;

  final String name;
  final String description;
  final List<PresetBlock> blocks;
  final String prefill;
  final String authorsNote;
  final int authorsNoteDepth;
  final bool enabled;
  final bool isDefault;

  /// SillyTavern prompt_order identifiers when imported from a preset.
  final List<String> promptOrder;
  final Map<String, Object?> promptOrderGroups;
  final Map<String, Object?> samplingJson;
  final Map<String, Object?> rawExtensions;
  final String source;
  final int revision;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// Selected SillyTavern `prompt_order` group character_id (kept inside
  /// `raw_extensions` so no schema migration is needed; stripped on export).
  static const String activeOrderGroupKey = '__aster_active_order_character_id';

  String? get activePromptOrderCharacterId {
    final Object? value = rawExtensions[activeOrderGroupKey];
    if (value == null) return null;
    return value is String ? value : value.toString();
  }

  Preset withActivePromptOrderCharacterId(String? characterId) {
    final Map<String, Object?> next = Map<String, Object?>.of(rawExtensions);
    if (characterId == null || characterId.isEmpty) {
      next.remove(activeOrderGroupKey);
    } else {
      next[activeOrderGroupKey] = characterId;
    }
    return copyWith(rawExtensions: next);
  }

  Preset copyWith({
    String? name,
    String? storyId,
    bool clearStory = false,
    String? description,
    List<PresetBlock>? blocks,
    String? prefill,
    String? authorsNote,
    int? authorsNoteDepth,
    bool? enabled,
    bool? isDefault,
    List<String>? promptOrder,
    Map<String, Object?>? promptOrderGroups,
    Map<String, Object?>? samplingJson,
    Map<String, Object?>? rawExtensions,
    String? source,
    int? revision,
    DateTime? updatedAt,
  }) {
    return Preset(
      id: id,
      storyId: clearStory ? null : (storyId ?? this.storyId),
      name: name ?? this.name,
      description: description ?? this.description,
      blocks: blocks ?? this.blocks,
      prefill: prefill ?? this.prefill,
      authorsNote: authorsNote ?? this.authorsNote,
      authorsNoteDepth: authorsNoteDepth ?? this.authorsNoteDepth,
      enabled: enabled ?? this.enabled,
      isDefault: isDefault ?? this.isDefault,
      promptOrder: promptOrder ?? this.promptOrder,
      promptOrderGroups: promptOrderGroups ?? this.promptOrderGroups,
      samplingJson: samplingJson ?? this.samplingJson,
      rawExtensions: rawExtensions ?? this.rawExtensions,
      source: source ?? this.source,
      revision: revision ?? this.revision,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  static Preset fromRow(Row r) => Preset(
        id: r['id']! as String,
        storyId: strOrNull(r['story_id']),
        name: asString(r['name']),
        description: asString(r['description']),
        blocks: _blocks(r['blocks']),
        prefill: asString(r['prefill']),
        authorsNote: asString(r['authors_note']),
        authorsNoteDepth: asInt(r['authors_note_depth'], 4),
        enabled: asInt(r['enabled'], 1) != 0,
        isDefault: asInt(r['is_default']) != 0,
        promptOrder: _stringListJson(r['prompt_order']),
        promptOrderGroups: _mapJson(r['prompt_order_groups']),
        samplingJson: _mapJson(r['sampling_json']),
        rawExtensions: _mapJson(r['raw_extensions']),
        source: asString(r['source'], 'manual'),
        revision: asInt(r['revision'], 1),
        createdAt: dtOf(r['created_at'] as int?),
        updatedAt: dtOf(r['updated_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'story_id': storyId,
        'name': name,
        'description': description,
        'blocks': jsonEncode(blocks.map((PresetBlock b) => b.toJson()).toList()),
        'prefill': prefill,
        'authors_note': authorsNote,
        'authors_note_depth': authorsNoteDepth,
        'enabled': enabled ? 1 : 0,
        'is_default': isDefault ? 1 : 0,
        'prompt_order': jsonEncode(promptOrder),
        'prompt_order_groups': jsonEncode(promptOrderGroups),
        'sampling_json': jsonEncode(samplingJson),
        'raw_extensions': jsonEncode(rawExtensions),
        'source': source,
        'revision': revision,
        'created_at': msOf(createdAt),
        'updated_at': msOf(updatedAt),
      };

  static Map<String, Object?> _mapJson(Object? raw) {
    Object? decoded = raw;
    if (raw is String) {
      if (raw.trim().isEmpty) return const <String, Object?>{};
      try {
        decoded = jsonDecode(raw);
      } on FormatException {
        return const <String, Object?>{};
      }
    }
    if (decoded is Map) {
      return decoded.map((Object? k, Object? v) => MapEntry<String, Object?>('$k', v));
    }
    return const <String, Object?>{};
  }

  static List<String> _stringListJson(Object? raw) {
    Object? decoded = raw;
    if (raw is String) {
      if (raw.trim().isEmpty) return const <String>[];
      try {
        decoded = jsonDecode(raw);
      } on FormatException {
        return const <String>[];
      }
    }
    if (decoded is List) return decoded.whereType<String>().toList(growable: false);
    return const <String>[];
  }

  static List<PresetBlock> _blocks(Object? raw) {
    if (raw is! String || raw.isEmpty) return const <PresetBlock>[];
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return const <PresetBlock>[];
      return decoded
          .whereType<Map<Object?, Object?>>()
          .map((Map<Object?, Object?> m) => PresetBlock.fromJson(asMap(m).cast<String, Object?>()))
          .toList(growable: false);
    } on FormatException {
      return const <PresetBlock>[];
    }
  }
}
