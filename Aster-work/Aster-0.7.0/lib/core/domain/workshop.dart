/// Authoring workshop: AI-interviewed creation of character cards and worlds.
///
/// Everything here is plain data so the whole studio (prompt building, draft
/// merging, saving) is testable without a widget tree. The conversation and
/// the draft live together in one [WorkshopSession] that is persisted as a
/// single JSON row, which is what makes "leave mid-creation and resume" work.
library;

import 'dart:convert';

enum WorkshopMode { character, world, combined, outline }

/// In combined mode the interview walks the world first, then characters.
enum WorkshopPhase { world, character, outline }

class WorkshopMessage {
  const WorkshopMessage({
    required this.role,
    required this.content,
    required this.at,
  });

  /// 'user' or 'assistant'.
  final String role;
  final String content;
  final DateTime at;

  bool get isUser => role == 'user';

  Map<String, Object?> toJson() => <String, Object?>{
        'role': role,
        'content': content,
        'at': at.millisecondsSinceEpoch,
      };

  static WorkshopMessage fromJson(Map<String, Object?> j) => WorkshopMessage(
        role: j['role'] as String? ?? 'user',
        content: j['content'] as String? ?? '',
        at: DateTime.fromMillisecondsSinceEpoch(j['at'] as int? ?? 0, isUtc: true),
      );
}

/// One worldbook entry inside a world draft. [id] is assigned when the entry
/// is created (by the model merge or by hand) and kept across saves, so
/// re-saving updates rows instead of duplicating them.
class LoreDraft {
  const LoreDraft({
    required this.id,
    this.title = '',
    this.content = '',
    this.keys = const <String>[],
  });

  final String id;
  final String title;
  final String content;
  final List<String> keys;

  LoreDraft copyWith({String? title, String? content, List<String>? keys}) => LoreDraft(
        id: id,
        title: title ?? this.title,
        content: content ?? this.content,
        keys: keys ?? this.keys,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'title': title,
        'content': content,
        'keys': keys,
      };

  static LoreDraft fromJson(Map<String, Object?> j) => LoreDraft(
        id: j['id'] as String? ?? '',
        title: j['title'] as String? ?? '',
        content: j['content'] as String? ?? '',
        keys: _strings(j['keys']),
      );
}

class CharacterDraft {
  const CharacterDraft({
    this.name = '',
    this.role = '',
    this.persona = '',
    this.speechStyle = '',
    this.appearance = '',
    this.background = '',
    this.goals = const <String>[],
    this.forbidden = const <String>[],
    this.speechExamples = const <String>[],
  });

  final String name;
  final String role;
  final String persona;
  final String speechStyle;
  final String appearance;
  final String background;
  final List<String> goals;
  final List<String> forbidden;
  final List<String> speechExamples;

  /// Scalar field names, used for lock keys and model updates.
  static const List<String> scalarFields = <String>[
    'name', 'role', 'persona', 'speechStyle', 'appearance', 'background',
  ];

  /// List field names; a model update replaces the whole list.
  static const List<String> listFields = <String>[
    'goals', 'forbidden', 'speechExamples',
  ];

  bool get isEmpty =>
      name.isEmpty &&
      role.isEmpty &&
      persona.isEmpty &&
      speechStyle.isEmpty &&
      appearance.isEmpty &&
      background.isEmpty &&
      goals.isEmpty &&
      forbidden.isEmpty &&
      speechExamples.isEmpty;

  CharacterDraft copyWith({
    String? name,
    String? role,
    String? persona,
    String? speechStyle,
    String? appearance,
    String? background,
    List<String>? goals,
    List<String>? forbidden,
    List<String>? speechExamples,
  }) =>
      CharacterDraft(
        name: name ?? this.name,
        role: role ?? this.role,
        persona: persona ?? this.persona,
        speechStyle: speechStyle ?? this.speechStyle,
        appearance: appearance ?? this.appearance,
        background: background ?? this.background,
        goals: goals ?? this.goals,
        forbidden: forbidden ?? this.forbidden,
        speechExamples: speechExamples ?? this.speechExamples,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'name': name,
        'role': role,
        'persona': persona,
        'speechStyle': speechStyle,
        'appearance': appearance,
        'background': background,
        'goals': goals,
        'forbidden': forbidden,
        'speechExamples': speechExamples,
      };

  static CharacterDraft fromJson(Map<String, Object?> j) => CharacterDraft(
        name: j['name'] as String? ?? '',
        role: j['role'] as String? ?? '',
        persona: j['persona'] as String? ?? '',
        speechStyle: j['speechStyle'] as String? ?? '',
        appearance: j['appearance'] as String? ?? '',
        background: j['background'] as String? ?? '',
        goals: _strings(j['goals']),
        forbidden: _strings(j['forbidden']),
        speechExamples: _strings(j['speechExamples']),
      );
}

class WorldDraft {
  const WorldDraft({
    this.title = '',
    this.premise = '',
    this.setting = '',
    this.rules = '',
    this.tone = '',
    this.outline = '',
    this.lore = const <LoreDraft>[],
  });

  final String title;
  final String premise;
  final String setting;
  final String rules;
  final String tone;

  /// Optional story-outline template: new stories created from this world
  /// start with it as their outline.
  final String outline;
  final List<LoreDraft> lore;

  static const List<String> scalarFields = <String>[
    'title', 'premise', 'setting', 'rules', 'tone', 'outline',
  ];

  bool get isEmpty =>
      title.isEmpty &&
      premise.isEmpty &&
      setting.isEmpty &&
      rules.isEmpty &&
      tone.isEmpty &&
      outline.isEmpty &&
      lore.isEmpty;

  WorldDraft copyWith({
    String? title,
    String? premise,
    String? setting,
    String? rules,
    String? tone,
    String? outline,
    List<LoreDraft>? lore,
  }) =>
      WorldDraft(
        title: title ?? this.title,
        premise: premise ?? this.premise,
        setting: setting ?? this.setting,
        rules: rules ?? this.rules,
        tone: tone ?? this.tone,
        outline: outline ?? this.outline,
        lore: lore ?? this.lore,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'title': title,
        'premise': premise,
        'setting': setting,
        'rules': rules,
        'tone': tone,
        'outline': outline,
        'lore': lore.map((LoreDraft e) => e.toJson()).toList(growable: false),
      };

  static WorldDraft fromJson(Map<String, Object?> j) => WorldDraft(
        title: j['title'] as String? ?? '',
        premise: j['premise'] as String? ?? '',
        setting: j['setting'] as String? ?? '',
        rules: j['rules'] as String? ?? '',
        tone: j['tone'] as String? ?? '',
        outline: j['outline'] as String? ?? '',
        lore: <LoreDraft>[
          if (j['lore'] is List)
            for (final Object? e in j['lore']! as List)
              if (e is Map) LoreDraft.fromJson(e.cast<String, Object?>()),
        ],
      );
}

/// A character stub the model proposes after the world is fleshed out.
class CharacterSeed {
  const CharacterSeed({this.name = '', this.role = '', this.hook = ''});

  final String name;
  final String role;
  final String hook;

  Map<String, Object?> toJson() => <String, Object?>{
        'name': name,
        'role': role,
        'hook': hook,
      };

  static CharacterSeed fromJson(Map<String, Object?> j) => CharacterSeed(
        name: j['name'] as String? ?? '',
        role: j['role'] as String? ?? '',
        hook: j['hook'] as String? ?? '',
      );
}

/// The whole in-progress creation. Persisted as one JSON blob; only one
/// session exists at a time (the "resume where you left off" contract).
class WorkshopSession {
  const WorkshopSession({
    required this.mode,
    this.phase = WorkshopPhase.world,
    this.worldId,
    this.messages = const <WorkshopMessage>[],
    this.character,
    this.world,
    this.outline = '',
    this.storyId,
    this.seeds = const <CharacterSeed>[],
    this.locked = const <String>{},
    this.savedWorldId,
    this.savedCharacterId,
    this.savedOutline = false,
    this.savedLoreIds = const <String>[],
    this.providerId,
    this.modelId,
    this.dirty = true,
    this.draftRevision = 0,
    required this.createdAt,
    required this.updatedAt,
  });

  final WorkshopMode mode;
  final WorkshopPhase phase;

  /// Existing world the interview is anchored to (character mode), if any.
  final String? worldId;

  final List<WorkshopMessage> messages;
  final CharacterDraft? character;
  final WorldDraft? world;

  /// Outline mode: the free-text outline being co-written for [storyId].
  final String outline;
  final String? storyId;
  final List<CharacterSeed> seeds;

  /// Field keys the user edited by hand (`c.persona`, `w.rules`, `lore.<id>`).
  /// Model updates never overwrite a locked field until the user unlocks it.
  final Set<String> locked;

  final String? savedWorldId;
  final String? savedCharacterId;

  /// Outline mode: the outline was written to the target story.
  final bool savedOutline;

  /// Lore row ids written by the last save; a re-save removes rows that were
  /// deleted from the draft since then (and only those).
  final List<String> savedLoreIds;
  final String? providerId;
  final String? modelId;

  /// True when there are changes not yet written to worlds/characters.
  final bool dirty;

  /// Bumped whenever the model merges into the draft, so draft form fields
  /// re-initialize from the new values (manual typing does not bump it).
  final int draftRevision;

  final DateTime createdAt;
  final DateTime updatedAt;

  bool get hasUnsavedWork => dirty;

  bool get savedAnything => savedWorldId != null || savedCharacterId != null || savedOutline;

  WorkshopSession copyWith({
    WorkshopMode? mode,
    WorkshopPhase? phase,
    String? worldId,
    bool clearWorldId = false,
    List<WorkshopMessage>? messages,
    CharacterDraft? character,
    WorldDraft? world,
    String? outline,
    String? storyId,
    bool clearStoryId = false,
    List<CharacterSeed>? seeds,
    Set<String>? locked,
    String? savedWorldId,
    String? savedCharacterId,
    bool clearSavedCharacterId = false,
    bool? savedOutline,
    List<String>? savedLoreIds,
    String? providerId,
    bool clearProviderId = false,
    String? modelId,
    bool clearModelId = false,
    bool? dirty,
    int? draftRevision,
    DateTime? updatedAt,
  }) =>
      WorkshopSession(
        mode: mode ?? this.mode,
        phase: phase ?? this.phase,
        worldId: clearWorldId ? null : (worldId ?? this.worldId),
        messages: messages ?? this.messages,
        character: character ?? this.character,
        world: world ?? this.world,
        outline: outline ?? this.outline,
        storyId: clearStoryId ? null : (storyId ?? this.storyId),
        seeds: seeds ?? this.seeds,
        locked: locked ?? this.locked,
        savedWorldId: savedWorldId ?? this.savedWorldId,
        savedCharacterId:
            clearSavedCharacterId ? null : (savedCharacterId ?? this.savedCharacterId),
        savedOutline: savedOutline ?? this.savedOutline,
        savedLoreIds: savedLoreIds ?? this.savedLoreIds,
        providerId: clearProviderId ? null : (providerId ?? this.providerId),
        modelId: clearModelId ? null : (modelId ?? this.modelId),
        dirty: dirty ?? this.dirty,
        draftRevision: draftRevision ?? this.draftRevision,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'mode': mode.name,
        'phase': phase.name,
        'worldId': worldId,
        'messages': messages.map((WorkshopMessage m) => m.toJson()).toList(growable: false),
        'character': character?.toJson(),
        'world': world?.toJson(),
        'outline': outline,
        'storyId': storyId,
        'seeds': seeds.map((CharacterSeed s) => s.toJson()).toList(growable: false),
        'locked': locked.toList(growable: false),
        'savedWorldId': savedWorldId,
        'savedCharacterId': savedCharacterId,
        'savedOutline': savedOutline,
        'savedLoreIds': savedLoreIds,
        'providerId': providerId,
        'modelId': modelId,
        'dirty': dirty,
        'draftRevision': draftRevision,
        'createdAt': createdAt.millisecondsSinceEpoch,
        'updatedAt': updatedAt.millisecondsSinceEpoch,
      };

  static WorkshopSession fromJson(Map<String, Object?> j) => WorkshopSession(
        mode: WorkshopMode.values.firstWhere(
          (WorkshopMode m) => m.name == j['mode'],
          orElse: () => WorkshopMode.character,
        ),
        phase: WorkshopPhase.values.firstWhere(
          (WorkshopPhase p) => p.name == j['phase'],
          orElse: () => WorkshopPhase.world,
        ),
        worldId: j['worldId'] as String?,
        messages: <WorkshopMessage>[
          if (j['messages'] is List)
            for (final Object? m in j['messages']! as List)
              if (m is Map) WorkshopMessage.fromJson(m.cast<String, Object?>()),
        ],
        character: j['character'] is Map
            ? CharacterDraft.fromJson((j['character']! as Map).cast<String, Object?>())
            : null,
        world: j['world'] is Map
            ? WorldDraft.fromJson((j['world']! as Map).cast<String, Object?>())
            : null,
        outline: j['outline'] as String? ?? '',
        storyId: j['storyId'] as String?,
        seeds: <CharacterSeed>[
          if (j['seeds'] is List)
            for (final Object? s in j['seeds']! as List)
              if (s is Map) CharacterSeed.fromJson(s.cast<String, Object?>()),
        ],
        locked: _strings(j['locked']).toSet(),
        savedWorldId: j['savedWorldId'] as String?,
        savedCharacterId: j['savedCharacterId'] as String?,
        savedOutline: j['savedOutline'] as bool? ?? false,
        savedLoreIds: _strings(j['savedLoreIds']),
        providerId: j['providerId'] as String?,
        modelId: j['modelId'] as String?,
        dirty: j['dirty'] as bool? ?? true,
        draftRevision: j['draftRevision'] as int? ?? 0,
        createdAt: DateTime.fromMillisecondsSinceEpoch(j['createdAt'] as int? ?? 0, isUtc: true),
        updatedAt: DateTime.fromMillisecondsSinceEpoch(j['updatedAt'] as int? ?? 0, isUtc: true),
      );

  String encode() => jsonEncode(toJson());

  static WorkshopSession? tryDecode(String raw) {
    try {
      final Object? j = jsonDecode(raw);
      if (j is Map) return fromJson(j.cast<String, Object?>());
    } on FormatException {
      return null;
    }
    return null;
  }
}

List<String> _strings(Object? v) => <String>[
      if (v is List)
        for (final Object? e in v)
          if (e is String && e.trim().isNotEmpty) e.trim(),
    ];