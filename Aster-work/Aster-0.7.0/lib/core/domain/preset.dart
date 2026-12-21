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
  });

  final String identifier;
  final String name;
  final String content;

  /// `system`, `user` or `assistant`.
  final String role;

  final bool enabled;

  /// Injection depth for this block (0 = in the static prefix).
  final int depth;

  /// When true the content is injected as a system message even if [role] is not
  /// `system`.
  final bool systemPrompt;

  /// Placeholder name (`chatHistory`, `worldInfoBefore`, …) or empty for text.
  final String marker;

  bool get isMarker => marker.isNotEmpty;

  PresetBlock copyWith({
    String? name,
    String? content,
    String? role,
    bool? enabled,
    int? depth,
    bool? systemPrompt,
    String? marker,
  }) {
    return PresetBlock(
      identifier: identifier,
      name: name ?? this.name,
      content: content ?? this.content,
      role: role ?? this.role,
      enabled: enabled ?? this.enabled,
      depth: depth ?? this.depth,
      systemPrompt: systemPrompt ?? this.systemPrompt,
      marker: marker ?? this.marker,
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
      );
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
  final DateTime createdAt;
  final DateTime updatedAt;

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
        'created_at': msOf(createdAt),
        'updated_at': msOf(updatedAt),
      };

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
