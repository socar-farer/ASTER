import 'dart:convert';

import 'common.dart';

/// A self-contained fictional setting: the largest authoring unit.
class World {
  const World({
    required this.id,
    required this.title,
    required this.premise,
    required this.setting,
    required this.rules,
    required this.tone,
    required this.createdAt,
    required this.updatedAt,
    this.status = EntityStatus.active,
    this.coverPath,
    this.extra = const <String, Object?>{},
  });

  final String id;
  final String title;

  /// One-paragraph hook: what the player is dropped into.
  final String premise;

  /// Place, period, technology level, social texture.
  final String setting;

  /// Hard world rules the model must never break (physics, magic costs, law).
  final String rules;

  /// Default narrative voice for this world.
  final String tone;

  final DateTime createdAt;
  final DateTime updatedAt;
  final EntityStatus status;
  final String? coverPath;

  /// Forward-compatible bag for fields added by newer versions.
  final Json extra;

  /// World-level outline / campaign template. Kept in `extra['outlineTemplate']`
  /// so existing workshop drafts, old databases and backups stay compatible;
  /// editors and prompts read it through this typed getter.
  String get outline {
    final Object? value = extra['outlineTemplate'];
    return value is String ? value.trim() : '';
  }

  World copyWith({
    String? title,
    String? premise,
    String? setting,
    String? rules,
    String? tone,
    DateTime? updatedAt,
    EntityStatus? status,
    String? coverPath,
    Json? extra,
    String? outline,
  }) {
    Json nextExtra = extra ?? this.extra;
    if (outline != null) {
      nextExtra = <String, Object?>{...nextExtra, 'outlineTemplate': outline.trim()};
    }
    return World(
      id: id,
      title: title ?? this.title,
      premise: premise ?? this.premise,
      setting: setting ?? this.setting,
      rules: rules ?? this.rules,
      tone: tone ?? this.tone,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      status: status ?? this.status,
      coverPath: coverPath ?? this.coverPath,
      extra: nextExtra,
    );
  }

  static World fromRow(Row r) => World(
        id: r['id']! as String,
        title: (r['title'] as String?) ?? '',
        premise: (r['premise'] as String?) ?? '',
        setting: (r['setting'] as String?) ?? '',
        rules: (r['rules'] as String?) ?? '',
        tone: (r['tone'] as String?) ?? '',
        createdAt: dtOf(r['created_at'] as int?),
        updatedAt: dtOf(r['updated_at'] as int?),
        status: statusFrom(r['status'] as String?),
        coverPath: strOrNull(r['cover_path']),
        extra: r['extra'] is String ? _decode(r['extra']! as String) : const <String, Object?>{},
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'title': title,
        'premise': premise,
        'setting': setting,
        'rules': rules,
        'tone': tone,
        'created_at': msOf(createdAt),
        'updated_at': msOf(updatedAt),
        'status': kStatusName[status],
        'cover_path': coverPath,
        'extra': jsonEncode(extra),
      };
}

/// One world-wide message search result, with enough context to jump to it.
class WorldMessageHit {
  const WorldMessageHit({
    required this.messageId,
    required this.storyId,
    required this.storyTitle,
    required this.branchId,
    required this.branchName,
    required this.seq,
    required this.role,
    required this.content,
    required this.createdAt,
    this.characterId,
  });

  final String messageId;
  final String storyId;
  final String storyTitle;
  final String branchId;
  final String branchName;
  final int seq;
  final String role;
  final String? characterId;
  final String content;
  final DateTime createdAt;
}

/// A cast member the model may voice.
class Character {
  const Character({
    required this.id,
    required this.worldId,
    required this.name,
    this.role = '',
    this.persona = '',
    this.speechStyle = '',
    this.appearance = '',
    this.background = '',
    this.goals = const <String>[],
    this.forbidden = const <String>[],
    this.sortOrder = 0,
    this.isNarrator = false,
    this.status = EntityStatus.active,
    this.avatarPath,
    this.speechExamples = const <String>[],
    this.themeColor,
    this.identityId,
    this.importance = 3,
    this.aliases = const <String>[],
    this.extra = const <String, Object?>{},
    this.cardJson = const <String, Object?>{},
  });

  final String id;
  final String worldId;
  final String name;

  /// Narrative function, e.g. "the rival captain".
  final String role;

  /// Instructions written in second person about who this character is.
  final String persona;

  /// How they talk: vocabulary, rhythm, verbal tics.
  final String speechStyle;

  final String appearance;
  final String background;

  /// What the character is actively trying to get.
  final List<String> goals;

  /// Hard "never" lines (oaths, taboos) enforced in prompts.
  final List<String> forbidden;

  final int sortOrder;

  /// The narrator pseudo-character that writes scene prose.
  final bool isNarrator;

  final EntityStatus status;
  final String? avatarPath;

  /// Verbatim lines this character has actually said. They teach the model the
  /// voice far more reliably than an adjective list, so they are injected as a
  /// dedicated block rather than folded into [speechStyle].
  final List<String> speechExamples;

  /// Accent colour for the character's dialogue card (ARGB). Null means the UI
  /// derives a stable colour from the name.
  final int? themeColor;

  /// Optional global identity. Only set when the user explicitly links two
  /// characters (possibly in different worlds) as the same person; shared
  /// long-term memory is keyed by [memoryKey] so same-name characters never
  /// merge by accident.
  final String? identityId;

  /// Stable key used by shared memory: the linked identity when present,
  /// otherwise this character's own id.
  String get memoryKey => identityId?.trim().isNotEmpty == true ? identityId!.trim() : id;

  /// Story weight 1 (walk-on) .. 5 (core cast). Drives prompt ordering, cast
  /// emphasis and group-chat turn probability; default 3 keeps old rows neutral.
  final int importance;

  /// Other names/titles the player or narrator may use for this character.
  /// Group-chat mention detection and prompt canon both honour them.
  final List<String> aliases;

  final Json extra;

  /// Raw character-card payload preserved for round-trip export.
  final Json cardJson;

  /// Canonical names used to detect a mention, deduplicated and non-empty.
  List<String> get mentionNames {
    final List<String> out = <String>[];
    for (final String raw in <String>[name, ...aliases]) {
      final String text = raw.trim();
      if (text.isEmpty || out.contains(text)) continue;
      out.add(text);
    }
    return out;
  }

  Character copyWith({
    String? name,
    String? role,
    String? persona,
    String? speechStyle,
    String? appearance,
    String? background,
    List<String>? goals,
    List<String>? forbidden,
    int? sortOrder,
    bool? isNarrator,
    EntityStatus? status,
    String? avatarPath,
    bool clearAvatar = false,
    List<String>? speechExamples,
    int? themeColor,
    bool clearThemeColor = false,
    String? identityId,
    bool clearIdentity = false,
    int? importance,
    List<String>? aliases,
    Json? extra,
    Json? cardJson,
  }) {
    return Character(
      id: id,
      worldId: worldId,
      name: name ?? this.name,
      role: role ?? this.role,
      persona: persona ?? this.persona,
      speechStyle: speechStyle ?? this.speechStyle,
      appearance: appearance ?? this.appearance,
      background: background ?? this.background,
      goals: goals ?? this.goals,
      forbidden: forbidden ?? this.forbidden,
      sortOrder: sortOrder ?? this.sortOrder,
      isNarrator: isNarrator ?? this.isNarrator,
      status: status ?? this.status,
      avatarPath: clearAvatar ? null : (avatarPath ?? this.avatarPath),
      speechExamples: speechExamples ?? this.speechExamples,
      themeColor: clearThemeColor ? null : (themeColor ?? this.themeColor),
      identityId: clearIdentity ? null : (identityId ?? this.identityId),
      importance: (importance ?? this.importance).clamp(1, 5),
      aliases: aliases ?? this.aliases,
      extra: extra ?? this.extra,
      cardJson: cardJson ?? this.cardJson,
    );
  }

  static Character fromRow(Row r) => Character(
        id: r['id']! as String,
        worldId: r['world_id']! as String,
        name: (r['name'] as String?) ?? '',
        role: (r['role'] as String?) ?? '',
        persona: (r['persona'] as String?) ?? '',
        speechStyle: (r['speech_style'] as String?) ?? '',
        appearance: (r['appearance'] as String?) ?? '',
        background: (r['background'] as String?) ?? '',
        goals: stringsOf(r['goals'] is String ? _decodeList(r['goals']! as String) : null),
        forbidden:
            stringsOf(r['forbidden'] is String ? _decodeList(r['forbidden']! as String) : null),
        sortOrder: intOr(r['sort_order'], 0),
        isNarrator: intOr(r['is_narrator'], 0) != 0,
        status: statusFrom(r['status'] as String?),
        avatarPath: strOrNull(r['avatar_path']),
        speechExamples: stringsOf(
            r['speech_examples'] is String ? _decodeList(r['speech_examples']! as String) : null),
        themeColor: r['theme_color'] as int?,
        identityId: strOrNull(r['identity_id']),
        importance: intOr(r['importance'], 3).clamp(1, 5),
        aliases: stringsOf(r['aliases'] is String ? _decodeList(r['aliases']! as String) : null),
        extra: r['extra'] is String ? _decode(r['extra']! as String) : const <String, Object?>{},
        cardJson: r['card_json'] is String
            ? _decode(r['card_json']! as String)
            : const <String, Object?>{},
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'world_id': worldId,
        'name': name,
        'role': role,
        'persona': persona,
        'speech_style': speechStyle,
        'appearance': appearance,
        'background': background,
        'goals': jsonEncode(goals),
        'forbidden': jsonEncode(forbidden),
        'sort_order': sortOrder,
        'is_narrator': isNarrator ? 1 : 0,
        'status': kStatusName[status],
        'avatar_path': avatarPath,
        'speech_examples': jsonEncode(speechExamples),
        'theme_color': themeColor,
        'identity_id': identityId,
        'importance': importance.clamp(1, 5),
        'aliases': jsonEncode(aliases),
        'extra': jsonEncode(extra),
        'card_json': jsonEncode(cardJson),
      };
}

/// The player's in-world identity. Kept separate from [Character] because it is
/// never voiced by the model and never enters the character broadcast channel.
class Persona {
  const Persona({
    required this.id,
    required this.worldId,
    required this.name,
    this.description = '',
    this.appearance = '',
    this.speechStyle = '',
    this.pronouns = '',
    this.extra = const <String, Object?>{},
  });

  final String id;
  final String worldId;
  final String name;
  final String description;
  final String appearance;
  final String speechStyle;
  final String pronouns;
  final Json extra;

  static Persona fromRow(Row r) => Persona(
        id: r['id']! as String,
        worldId: r['world_id']! as String,
        name: (r['name'] as String?) ?? '',
        description: (r['description'] as String?) ?? '',
        appearance: (r['appearance'] as String?) ?? '',
        speechStyle: (r['speech_style'] as String?) ?? '',
        pronouns: (r['pronouns'] as String?) ?? '',
        extra: r['extra'] is String ? _decode(r['extra']! as String) : const <String, Object?>{},
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'world_id': worldId,
        'name': name,
        'description': description,
        'appearance': appearance,
        'speech_style': speechStyle,
        'pronouns': pronouns,
        'extra': jsonEncode(extra),
      };
}

Json _decode(String raw) {
  try {
    final Object? v = jsonDecode(raw);
    if (v is Map) return v.map((Object? k, Object? val) => MapEntry(k.toString(), val));
  } on FormatException {
    return <String, Object?>{};
  }
  return <String, Object?>{};
}

List<Object?> _decodeList(String raw) {
  try {
    final Object? v = jsonDecode(raw);
    if (v is List) return v;
  } on FormatException {
    return const <Object?>[];
  }
  return const <Object?>[];
}
