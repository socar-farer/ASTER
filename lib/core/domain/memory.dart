import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'common.dart';

/// The four memory layers, from freshest to most durable.
///
/// Each layer answers a different question and has a different cost of being
/// wrong, which is why they are not one table with a "kind" column:
///
///  * [immediate] - the last few exchanges verbatim. Wrong here = "what did she
///    just say?". Cheap to rebuild, expensive to keep for a long arc.
///  * [scene] - a compressed summary of the current scene. Wrong here = the
///    model forgets why the room is tense.
///  * [arc] - what has happened across many scenes. Wrong here = the plot
///    drifts or repeats.
///  * [canon] - settled facts that must never regress (someone died, a door was
///    destroyed). Wrong here = a continuity break the player will notice.
enum MemoryLayer {
  immediate,
  scene,
  arc,
  canon,
}

/// Three knowledge perspectives. The same event is stored differently for each,
/// because a character not present at a scene must not "remember" it.
enum CognitionLayer {
  /// What actually happened (world truth, narratively authoritative).
  objective,

  /// What one character knows or believes - possibly wrong.
  character,

  /// What the player has been shown (UI recaps, unlocked lore).
  player,
}

MemoryLayer _layerFrom(String? s) => MemoryLayer.values.firstWhere(
      (MemoryLayer l) => l.name == s,
      orElse: () => MemoryLayer.scene,
    );

/// Where a memory lives.
///
/// [story] rows belong to exactly one story and disappear with it. [character]
/// rows are long-term facts the user chose to share; they are keyed by a stable
/// character identity, survive the deletion of their source story, and can be
/// inherited by every story that features that character.
enum MemoryScope { story, character }

/// Lifecycle of a remembered fact.
///
/// [pending] marks a fact whose source branch changed and that now needs the
/// user's confirmation; [conflict] marks two competing versions of the same
/// fact. Neither is silently treated as canon.
enum MemoryStatus { active, pending, conflict, superseded }

MemoryStatus _statusFrom(Object? raw) => MemoryStatus.values.firstWhere(
      (MemoryStatus s) => s.name == raw,
      orElse: () => MemoryStatus.active,
    );

MemoryScope _scopeFrom(Object? raw) => MemoryScope.values.firstWhere(
      (MemoryScope s) => s.name == raw,
      orElse: () => MemoryScope.story,
    );

/// Stable digest used to deduplicate shared facts. Whitespace-normalised so the
/// same sentence pasted twice does not create two rows.
String memoryContentHash(String content) =>
    sha256.convert(utf8.encode(content.trim().replaceAll(RegExp(r'\s+'), ' '))).toString();

/// A unit of remembered context.
class MemoryRecord {
  const MemoryRecord({
    required this.id,
    required this.layer,
    required this.content,
    required this.createdAt,
    this.storyId,
    this.branchId,
    this.cognition = CognitionLayer.objective,
    this.characterId,
    this.importance = 3,
    this.pinned = false,
    this.stale = false,
    this.fromSeq,
    this.toSeq,
    this.sourceTurnId,
    this.tags = const <String>[],
    this.scope = MemoryScope.story,
    this.ownerCharacterId,
    this.sourceStoryId,
    this.sourceBranchId,
    this.sourceMessageId,
    this.status = MemoryStatus.active,
    this.conflictKey,
    this.updatedAt,
    this.meta = const <String, Object?>{},
    this.supersedesId,
  });

  final String id;

  /// The story that currently owns a story-scoped row. Null for shared rows.
  final String? storyId;

  final String? branchId;
  final MemoryLayer layer;
  final CognitionLayer cognition;

  /// Set when [cognition] is [CognitionLayer.character].
  final String? characterId;

  final String content;

  /// 1 (trivia) .. 5 (must not be forgotten). Drives recall ranking.
  final int importance;

  final bool pinned;

  /// Set when the messages this covers were edited or a branch was forked.
  final bool stale;

  final int? fromSeq;
  final int? toSeq;
  final String? sourceTurnId;
  final List<String> tags;
  final DateTime createdAt;

  /// [MemoryScope.story] by default; shared rows use [MemoryScope.character].
  final MemoryScope scope;

  /// Stable identity key the shared row belongs to (a character id, or a
  /// user-created global identity). Null for story-scoped rows.
  final String? ownerCharacterId;

  /// Where the fact came from. For shared rows this survives the deletion of the
  /// source story (the column is `ON DELETE SET NULL`).
  final String? sourceStoryId;
  final String? sourceBranchId;
  final String? sourceMessageId;

  final MemoryStatus status;

  /// Optional normalised fact key ("linhe.eye-colour"). Two shared rows with the
  /// same owner and key but different text are surfaced as a conflict instead of
  /// letting the newer one overwrite the older.
  final String? conflictKey;

  final DateTime? updatedAt;

  /// Structured payload produced by the summarizer (events / facts / promises /
  /// foreshadowing / relationships / knowledge / quotes). Empty for legacy rows.
  /// Injected as readable text in [content]; this keeps the machine-readable
  /// copy for debugging, backup and future tooling.
  final Json meta;

  /// Id of the older fact this record replaced (same story/conflict key).
  final String? supersedesId;

  bool get isShared => scope == MemoryScope.character;

  bool get needsConfirmation => status != MemoryStatus.active;

  bool get isSuperseded => status == MemoryStatus.superseded;

  String get contentHash => memoryContentHash(content);

  /// Story the fact originated in, falling back to the owning story.
  String? get originStoryId => sourceStoryId ?? storyId;

  // ------------------------------------------------------- structured meta
  //
  // The summarizer stores a machine-readable payload in `meta_json`. These
  // getters give recall and diagnostics one tolerant place to read the RP-OS
  // conventions (memoryType / entities / relations / validity / confidence /
  // provenance) while remaining backward compatible with legacy rows.

  String get memoryType {
    final Object? raw = meta['memoryType'];
    if (raw is String && raw.trim().isNotEmpty) return raw.trim();
    switch (layer) {
      case MemoryLayer.immediate:
        return 'episodic';
      case MemoryLayer.scene:
        return 'episodic';
      case MemoryLayer.arc:
        return 'semantic';
      case MemoryLayer.canon:
        return 'semantic';
    }
  }

  /// Stable entity references (character ids, names, aliases, places, items).
  List<String> get metaEntities {
    final Object? raw = meta['entities'];
    if (raw is List) {
      return raw
          .map((Object? e) => e?.toString().trim() ?? '')
          .where((String e) => e.isNotEmpty)
          .toList(growable: false);
    }
    if (raw is String && raw.trim().isNotEmpty) {
      return <String>[raw.trim()];
    }
    return const <String>[];
  }

  List<Map<String, Object?>> get metaRelations {
    final Object? raw = meta['relations'];
    if (raw is! List) return const <Map<String, Object?>>[];
    final List<Map<String, Object?>> out = <Map<String, Object?>>[];
    for (final Object? item in raw) {
      if (item is Map) {
        out.add(item.map((Object? k, Object? v) => MapEntry(k.toString(), v)));
      }
    }
    return out;
  }

  /// Explicit temporal validity window from meta. `fromSeq`/`toSeq` remain the
  /// transcript coverage range; only an explicit `validToSeq` marks a fact as
  /// expired, so old summaries do not vanish just because newer turns happened.
  int? get explicitValidFromSeq => meta['validFromSeq'] is num
      ? (meta['validFromSeq']! as num).toInt()
      : (meta['validFrom'] is num ? (meta['validFrom']! as num).toInt() : null);

  int? get explicitValidToSeq => meta['validToSeq'] is num
      ? (meta['validToSeq']! as num).toInt()
      : (meta['validTo'] is num ? (meta['validTo']! as num).toInt() : null);

  int? get validFromSeq => explicitValidFromSeq ?? fromSeq;

  int? get validToSeq => explicitValidToSeq;

  bool isValidAt(int seq) {
    final int? from = explicitValidFromSeq ?? fromSeq;
    final int? to = explicitValidToSeq;
    if (from != null && seq < from) return false;
    if (to != null && seq > to) return false;
    return true;
  }

  /// 0..1 confidence. Player-confirmed canon/pins outrank inferred summaries.
  double get confidence {
    final Object? raw = meta['confidence'];
    if (raw is num) return raw.toDouble().clamp(0.0, 1.0).toDouble();
    if (pinned || layer == MemoryLayer.canon) return 1.0;
    if (status == MemoryStatus.pending) return 0.4;
    if (status == MemoryStatus.conflict) return 0.5;
    return 0.7;
  }

  List<String> get evidence {
    final Object? raw = meta['evidence'];
    if (raw is String && raw.trim().isNotEmpty) return <String>[raw.trim()];
    if (raw is List) {
      return raw
          .map((Object? e) => e?.toString().trim() ?? '')
          .where((String e) => e.isNotEmpty)
          .toList(growable: false);
    }
    return const <String>[];
  }

  List<String> get sourceMessageIds {
    final Object? raw = meta['sourceMessageIds'];
    if (raw is List) {
      return raw
          .map((Object? e) => e?.toString() ?? '')
          .where((String e) => e.isNotEmpty)
          .toList(growable: false);
    }
    return const <String>[];
  }

  List<String> get consolidatedFrom {
    final Object? raw = meta['consolidatedFrom'];
    if (raw is List) {
      return raw
          .map((Object? e) => e?.toString() ?? '')
          .where((String e) => e.isNotEmpty)
          .toList(growable: false);
    }
    return const <String>[];
  }

  MemoryRecord copyWith({
    bool? stale,
    bool? pinned,
    int? importance,
    String? content,
    List<String>? tags,
    MemoryStatus? status,
    String? ownerCharacterId,
    String? conflictKey,
    MemoryScope? scope,
    String? sourceStoryId,
    String? sourceBranchId,
    String? sourceTurnId,
    MemoryLayer? layer,
    CognitionLayer? cognition,
    String? characterId,
    bool clearCharacter = false,
    DateTime? updatedAt,
    Json? meta,
    String? supersedesId,
    bool clearOwner = false,
    bool clearConflictKey = false,
  }) =>
      MemoryRecord(
        id: id,
        storyId: storyId,
        branchId: branchId,
        layer: layer ?? this.layer,
        cognition: cognition ?? this.cognition,
        characterId: clearCharacter ? null : (characterId ?? this.characterId),
        content: content ?? this.content,
        importance: importance ?? this.importance,
        pinned: pinned ?? this.pinned,
        stale: stale ?? this.stale,
        fromSeq: fromSeq,
        toSeq: toSeq,
        sourceTurnId: sourceTurnId ?? this.sourceTurnId,
        tags: tags ?? this.tags,
        createdAt: createdAt,
        scope: scope ?? this.scope,
        ownerCharacterId: clearOwner ? null : (ownerCharacterId ?? this.ownerCharacterId),
        sourceStoryId: sourceStoryId ?? this.sourceStoryId,
        sourceBranchId: sourceBranchId ?? this.sourceBranchId,
        sourceMessageId: sourceMessageId,
        status: status ?? this.status,
        conflictKey: clearConflictKey ? null : (conflictKey ?? this.conflictKey),
        updatedAt: updatedAt ?? this.updatedAt,
        meta: meta ?? this.meta,
        supersedesId: supersedesId ?? this.supersedesId,
      );

  static MemoryRecord fromRow(Row r) => MemoryRecord(
        id: r['id']! as String,
        storyId: strOrNull(r['story_id']),
        branchId: strOrNull(r['branch_id']),
        layer: _layerFrom(r['layer'] as String?),
        cognition: CognitionLayer.values.firstWhere(
          (CognitionLayer c) => c.name == r['cognition'],
          orElse: () => CognitionLayer.objective,
        ),
        characterId: strOrNull(r['character_id']),
        content: (r['content'] as String?) ?? '',
        importance: intOr(r['importance'], 3),
        pinned: intOr(r['pinned'], 0) != 0,
        stale: intOr(r['stale'], 0) != 0,
        fromSeq: r['from_seq'] as int?,
        toSeq: r['to_seq'] as int?,
        sourceTurnId: strOrNull(r['source_turn_id']),
        tags: r['tags'] is String ? _list(r['tags']! as String) : const <String>[],
        createdAt: dtOf(r['created_at'] as int?),
        scope: _scopeFrom(r['scope']),
        ownerCharacterId: strOrNull(r['owner_character_id']),
        sourceStoryId: strOrNull(r['source_story_id']),
        sourceBranchId: strOrNull(r['source_branch_id']),
        sourceMessageId: strOrNull(r['source_message_id']),
        status: _statusFrom(r['status']),
        conflictKey: strOrNull(r['conflict_key']),
        updatedAt: r['updated_at'] == null ? null : dtOf(r['updated_at'] as int?),
        meta: _jsonMap(r['meta_json']),
        supersedesId: strOrNull(r['supersedes_id']),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'story_id': storyId,
        'branch_id': branchId,
        'layer': layer.name,
        'cognition': cognition.name,
        'character_id': characterId,
        'content': content,
        'importance': importance,
        'pinned': pinned ? 1 : 0,
        'stale': stale ? 1 : 0,
        'from_seq': fromSeq,
        'to_seq': toSeq,
        'source_turn_id': sourceTurnId,
        'tags': jsonEncode(tags),
        'created_at': msOf(createdAt),
        'scope': scope.name,
        'owner_character_id': ownerCharacterId,
        'source_story_id': sourceStoryId,
        'source_branch_id': sourceBranchId,
        'source_message_id': sourceMessageId,
        'status': status.name,
        'conflict_key': conflictKey,
        'content_hash': contentHash,
        'updated_at': msOf(updatedAt ?? createdAt),
        'meta_json': jsonEncode(meta),
        'supersedes_id': supersedesId,
      };
}

Json _jsonMap(Object? raw) {
  if (raw is! String || raw.trim().isEmpty) return const <String, Object?>{};
  try {
    final Object? v = jsonDecode(raw);
    if (v is Map) {
      return v.map((Object? k, Object? val) => MapEntry(k.toString(), val));
    }
  } on FormatException {
    return const <String, Object?>{};
  }
  return const <String, Object?>{};
}

/// World lore ("lorebook") entry, injected by keyword match or always-on.
/// Where a lore entry is injected in the compiled prompt. Mirrors the
/// SillyTavern position vocabulary so exported World Info round-trips.
const String kLorePosBeforeChar = 'before_char';
const String kLorePosAfterChar = 'after_char';
const String kLorePosBeforeAuthorsNote = 'before_authors_note';
const String kLorePosAfterAuthorsNote = 'after_authors_note';
const String kLorePosAtDepth = 'at_depth';

class LoreEntry {
  const LoreEntry({
    required this.id,
    required this.worldId,
    required this.title,
    required this.content,
    this.keys = const <String>[],
    this.secondaryKeys = const <String>[],
    this.priority = 3,
    this.enabled = true,
    this.constant = false,
    this.caseSensitive = false,
    this.probability = 100,
    this.position = kLorePosAfterChar,
    this.depth = 4,
    this.recursive = false,
    this.storyId,
    this.insertionOrder = 100,
    this.selective = true,
    this.selectiveLogic = 0,
    this.matchWholeWords = false,
    this.characterId,
    this.sourceKind = kLoreSourceManual,
    this.sourceRef = '',
    this.useRegex = false,
    this.injectionRole = 'system',
    this.budgetProtected = false,
  });

  final String id;
  final String worldId;
  final String title;

  /// Trigger words. Empty + [constant] = always injected.
  final List<String> keys;

  /// Optional second filter: one of these must also appear (AND with [keys]).
  final List<String> secondaryKeys;

  final String content;
  final int priority;
  final bool enabled;

  /// Always inject while the story is active, regardless of recent text.
  final bool constant;

  final bool caseSensitive;

  /// 0–100 chance of being injected on a hit. 100 disables the roll.
  final int probability;

  /// One of the `kLorePos*` constants.
  final String position;

  /// How many messages back an [kLorePosAtDepth] entry is inserted.
  final int depth;

  /// Allow this entry's own text to trigger other entries.
  final bool recursive;

  /// Optional per-story override of a world entry.
  final String? storyId;

  /// SillyTavern insertion order inside a slot (lower goes first).
  final int insertionOrder;

  /// Whether [secondaryKeys] are checked at all (`selective`).
  final bool selective;

  /// 0 = AND ANY, 1 = NOT ALL, 2 = NOT ANY, 3 = AND ALL.
  final int selectiveLogic;

  /// Match Latin trigger keys on word boundaries.
  final bool matchWholeWords;

  /// Owning card when this entry came from a card's embedded `character_book`.
  final String? characterId;

  /// `manual` for user-authored entries, `card` for embedded book imports,
  /// `import` for World Info files. Used to clean up only what an import owns.
  final String sourceKind;

  /// Import batch/owner tag (e.g. the importing character id) for safe cleanup.
  final String sourceRef;

  /// Treat trigger keys as regular expressions instead of plain substrings.
  final bool useRegex;

  /// Role used when injecting this entry (`system`, `user`, or `assistant`).
  final String injectionRole;

  /// When true the context budgeter may not drop this entry to fit the budget.
  final bool budgetProtected;

  bool get isImported => sourceKind != kLoreSourceManual;

  /// True when any trigger key is matched as a regular expression (either
  /// because [useRegex] is on or because the key is written `/pattern/flags`).
  bool get usesRegexKeys => keys.any((String k) => isLoreRegexKey(k, useRegex: useRegex));

  LoreEntry copyWith({
    String? title,
    String? content,
    List<String>? keys,
    List<String>? secondaryKeys,
    int? priority,
    bool? enabled,
    bool? constant,
    bool? caseSensitive,
    int? probability,
    String? position,
    int? depth,
    bool? recursive,
    String? storyId,
    bool clearStory = false,
    int? insertionOrder,
    bool? selective,
    int? selectiveLogic,
    bool? matchWholeWords,
    String? characterId,
    bool clearCharacter = false,
    String? sourceKind,
    String? sourceRef,
    bool? useRegex,
    String? injectionRole,
    bool? budgetProtected,
  }) {
    return LoreEntry(
      id: id,
      worldId: worldId,
      title: title ?? this.title,
      content: content ?? this.content,
      keys: keys ?? this.keys,
      secondaryKeys: secondaryKeys ?? this.secondaryKeys,
      priority: priority ?? this.priority,
      enabled: enabled ?? this.enabled,
      constant: constant ?? this.constant,
      caseSensitive: caseSensitive ?? this.caseSensitive,
      probability: probability ?? this.probability,
      position: position ?? this.position,
      depth: depth ?? this.depth,
      recursive: recursive ?? this.recursive,
      storyId: clearStory ? null : (storyId ?? this.storyId),
      insertionOrder: insertionOrder ?? this.insertionOrder,
      selective: selective ?? this.selective,
      selectiveLogic: (selectiveLogic ?? this.selectiveLogic).clamp(0, 3),
      matchWholeWords: matchWholeWords ?? this.matchWholeWords,
      characterId: clearCharacter ? null : (characterId ?? this.characterId),
      sourceKind: sourceKind ?? this.sourceKind,
      sourceRef: sourceRef ?? this.sourceRef,
      useRegex: useRegex ?? this.useRegex,
      injectionRole: injectionRole ?? this.injectionRole,
      budgetProtected: budgetProtected ?? this.budgetProtected,
    );
  }

  static LoreEntry fromRow(Row r) => LoreEntry(
        id: r['id']! as String,
        worldId: r['world_id']! as String,
        title: (r['title'] as String?) ?? '',
        content: (r['content'] as String?) ?? '',
        keys: r['keys'] is String ? _list(r['keys']! as String) : const <String>[],
        secondaryKeys: r['secondary_keys'] is String
            ? _list(r['secondary_keys']! as String)
            : const <String>[],
        priority: intOr(r['priority'], 3),
        enabled: intOr(r['enabled'], 1) != 0,
        constant: intOr(r['constant'], 0) != 0,
        caseSensitive: intOr(r['case_sensitive'], 0) != 0,
        probability: intOr(r['probability'], 100),
        position: (r['position'] as String?) ?? kLorePosAfterChar,
        depth: intOr(r['depth'], 4),
        recursive: intOr(r['recursive'], 0) != 0,
        storyId: strOrNull(r['story_id']),
        insertionOrder: intOr(r['insertion_order'], 100),
        selective: intOr(r['selective'], 1) != 0,
        selectiveLogic: intOr(r['selective_logic'], 0).clamp(0, 3),
        matchWholeWords: intOr(r['match_whole_words'], 0) != 0,
        characterId: strOrNull(r['character_id']),
        sourceKind: (r['source_kind'] as String?)?.trim().isNotEmpty == true
            ? r['source_kind']! as String
            : kLoreSourceManual,
        sourceRef: (r['source_ref'] as String?) ?? '',
        useRegex: intOr(r['use_regex'], 0) != 0,
        injectionRole: (r['injection_role'] as String?)?.isNotEmpty == true
            ? r['injection_role']! as String
            : 'system',
        budgetProtected: intOr(r['budget_protected'], 0) != 0,
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'world_id': worldId,
        'title': title,
        'content': content,
        'keys': jsonEncode(keys),
        'secondary_keys': jsonEncode(secondaryKeys),
        'priority': priority,
        'enabled': enabled ? 1 : 0,
        'constant': constant ? 1 : 0,
        'case_sensitive': caseSensitive ? 1 : 0,
        'probability': probability,
        'position': position,
        'depth': depth,
        'recursive': recursive ? 1 : 0,
        'story_id': storyId,
        // insertion_order reuses the existing v8 column.
        'insertion_order': insertionOrder,
        'selective': selective ? 1 : 0,
        'selective_logic': selectiveLogic.clamp(0, 3),
        'match_whole_words': matchWholeWords ? 1 : 0,
        'character_id': characterId,
        'source_kind': sourceKind,
        'source_ref': sourceRef,
        'use_regex': useRegex ? 1 : 0,
        'injection_role': injectionRole,
        'budget_protected': budgetProtected ? 1 : 0,
      };
}

const String kLoreSourceManual = 'manual';
const String kLoreSourceCard = 'card';
const String kLoreSourceImport = 'import';

/// Parses a `/pattern/flags` literal key. The closing `/` must be unescaped,
/// followed only by flags in `gims`, and `pattern` must be non-empty.
///
/// Returns null for ordinary text (including paths like `/usr/bin` whose tail
/// is not a flags suffix), which callers then treat as literal keys unless
/// `useRegex` is explicitly enabled.
({String pattern, bool ignoreCase})? loreRegexDelimitedParts(String key) {
  final String k = key.trim();
  if (k.length < 3 || !k.startsWith('/')) return null;
  int close = -1;
  for (int i = k.length - 1; i >= 1; i--) {
    if (k.codeUnitAt(i) != 0x2f) continue; // '/'
    int backslashes = 0;
    for (int j = i - 1; j >= 0 && k.codeUnitAt(j) == 0x5c; j--) {
      backslashes++;
    }
    if (backslashes.isEven) {
      close = i;
      break;
    }
  }
  if (close <= 1 || close >= k.length) return null;
  final String flags = k.substring(close + 1);
  if (!RegExp(r'^[gims]*$').hasMatch(flags)) return null;
  final String pattern = k.substring(1, close);
  if (pattern.isEmpty) return null;
  return (pattern: pattern, ignoreCase: flags.contains('i'));
}

/// Whether [key] should be matched as a regular expression: explicit
/// [useRegex] on the entry, or a standalone `/pattern/` / `/pattern/i` literal.
bool isLoreRegexKey(String key, {bool useRegex = false}) {
  final String k = key.trim();
  if (k.isEmpty) return false;
  return useRegex || loreRegexDelimitedParts(k) != null;
}

/// One belief held by one character ("knows", "suspects", "believes falsely").
class KnowledgeEntry {
  const KnowledgeEntry({
    required this.id,
    required this.storyId,
    required this.characterId,
    required this.subject,
    required this.statement,
    required this.createdAt,
    this.certainty = 1.0,
    this.knownSinceSeq,
    this.secret = false,
  });

  final String id;
  final String storyId;
  final String characterId;

  /// Who/what the knowledge is about.
  final String subject;

  final String statement;

  /// 0..1. Below ~0.5 the character suspects rather than knows.
  final double certainty;

  final int? knownSinceSeq;

  /// When true, the character will not speak of it unless pressed.
  final bool secret;

  final DateTime createdAt;

  KnowledgeEntry copyWith({double? certainty, bool? secret}) => KnowledgeEntry(
        id: id,
        storyId: storyId,
        characterId: characterId,
        subject: subject,
        statement: statement,
        certainty: certainty ?? this.certainty,
        knownSinceSeq: knownSinceSeq,
        secret: secret ?? this.secret,
        createdAt: createdAt,
      );

  static KnowledgeEntry fromRow(Row r) => KnowledgeEntry(
        id: r['id']! as String,
        storyId: r['story_id']! as String,
        characterId: r['character_id']! as String,
        subject: (r['subject'] as String?) ?? '',
        statement: (r['statement'] as String?) ?? '',
        certainty: (r['certainty'] as num?)?.toDouble() ?? 1,
        knownSinceSeq: r['known_since_seq'] as int?,
        secret: intOr(r['secret'], 0) != 0,
        createdAt: dtOf(r['created_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'story_id': storyId,
        'character_id': characterId,
        'subject': subject,
        'statement': statement,
        'certainty': certainty,
        'known_since_seq': knownSinceSeq,
        'secret': secret ? 1 : 0,
        'created_at': msOf(createdAt),
      };
}

List<String> _list(String raw) {
  try {
    final Object? v = jsonDecode(raw);
    if (v is List) return v.whereType<String>().toList(growable: false);
  } on FormatException {
    return const <String>[];
  }
  return const <String>[];
}
