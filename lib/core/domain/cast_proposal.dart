import 'dart:convert';

import 'common.dart';
import 'world.dart';

/// A candidate cast member proposed by the model in a ```cast block.
///
/// Nothing here is authoritative: proposals are validated deterministically and
/// only become a [Character] after the reader accepts (or explicitly opts into
/// auto-intake).
class CastProposalDraft {
  const CastProposalDraft({
    required this.name,
    this.role = '',
    this.persona = '',
    this.appearance = '',
    this.speechStyle = '',
    this.background = '',
    this.goals = const <String>[],
    this.aliases = const <String>[],
    this.importance = 2,
    this.reason = '',
    this.evidence = '',
  });

  final String name;
  final String role;
  final String persona;
  final String appearance;
  final String speechStyle;
  final String background;
  final List<String> goals;
  final List<String> aliases;
  final int importance;
  final String reason;
  final String evidence;

  Json toJson() => <String, Object?>{
        'name': name,
        'role': role,
        'persona': persona,
        'appearance': appearance,
        'speechStyle': speechStyle,
        'background': background,
        'goals': goals,
        'aliases': aliases,
        'importance': importance,
        'reason': reason,
        'evidence': evidence,
      };

  static CastProposalDraft? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String name = ((raw['name'] ?? '') as Object).toString().trim();
    if (name.isEmpty) return null;
    List<String> strings(Object? v) => v is List
        ? v
            .map((Object? e) => e?.toString().trim() ?? '')
            .where((String e) => e.isNotEmpty)
            .toList(growable: false)
        : (v is String && v.trim().isNotEmpty ? <String>[v.trim()] : const <String>[]);
    return CastProposalDraft(
      name: name,
      role: ((raw['role'] ?? '') as Object).toString().trim(),
      persona: ((raw['persona'] ?? '') as Object).toString().trim(),
      appearance: ((raw['appearance'] ?? '') as Object).toString().trim(),
      speechStyle: ((raw['speechStyle'] ?? '') as Object).toString().trim(),
      background: ((raw['background'] ?? '') as Object).toString().trim(),
      goals: strings(raw['goals']),
      aliases: strings(raw['aliases']),
      importance: raw['importance'] is num
          ? (raw['importance']! as num).toInt().clamp(1, 5)
          : 2,
      reason: ((raw['reason'] ?? '') as Object).toString().trim(),
      evidence: ((raw['evidence'] ?? '') as Object).toString().trim(),
    );
  }

  CastProposalDraft copyWith({
    String? name,
    String? role,
    String? persona,
    String? appearance,
    String? speechStyle,
    String? background,
    List<String>? goals,
    List<String>? aliases,
    int? importance,
    String? reason,
    String? evidence,
  }) =>
      CastProposalDraft(
        name: name ?? this.name,
        role: role ?? this.role,
        persona: persona ?? this.persona,
        appearance: appearance ?? this.appearance,
        speechStyle: speechStyle ?? this.speechStyle,
        background: background ?? this.background,
        goals: goals ?? this.goals,
        aliases: aliases ?? this.aliases,
        importance: (importance ?? this.importance).clamp(1, 5),
        reason: reason ?? this.reason,
        evidence: evidence ?? this.evidence,
      );
}

enum CastProposalStatus { pending, accepted, dismissed }

CastProposalStatus castProposalStatusFrom(Object? raw) => CastProposalStatus.values.firstWhere(
      (CastProposalStatus s) => s.name == raw,
      orElse: () => CastProposalStatus.pending,
    );

/// Persisted proposal row: the draft plus provenance and resolution state.
class CastProposal {
  const CastProposal({
    required this.id,
    required this.storyId,
    required this.draft,
    required this.createdAt,
    this.branchId,
    this.turnId,
    this.messageId,
    this.status = CastProposalStatus.pending,
    this.characterId,
    this.resolvedAt,
  });

  final String id;
  final String storyId;
  final String? branchId;
  final String? turnId;
  final String? messageId;
  final CastProposalDraft draft;
  final CastProposalStatus status;
  final String? characterId;
  final DateTime createdAt;
  final DateTime? resolvedAt;

  bool get isPending => status == CastProposalStatus.pending;

  CastProposal copyWith({
    CastProposalStatus? status,
    String? characterId,
    DateTime? resolvedAt,
    CastProposalDraft? draft,
  }) =>
      CastProposal(
        id: id,
        storyId: storyId,
        branchId: branchId,
        turnId: turnId,
        messageId: messageId,
        draft: draft ?? this.draft,
        status: status ?? this.status,
        characterId: characterId ?? this.characterId,
        createdAt: createdAt,
        resolvedAt: resolvedAt ?? this.resolvedAt,
      );

  static CastProposal fromRow(Row r) => CastProposal(
        id: r['id']! as String,
        storyId: r['story_id']! as String,
        branchId: strOrNull(r['branch_id']),
        turnId: strOrNull(r['turn_id']),
        messageId: strOrNull(r['message_id']),
        draft: CastProposalDraft.fromJson(_decode(r['payload_json'])) ??
            const CastProposalDraft(name: ''),
        status: castProposalStatusFrom(r['status']),
        characterId: strOrNull(r['character_id']),
        createdAt: dtOf(r['created_at'] as int?),
        resolvedAt: r['resolved_at'] == null ? null : dtOf(r['resolved_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'story_id': storyId,
        'branch_id': branchId,
        'turn_id': turnId,
        'message_id': messageId,
        'payload_json': jsonEncode(draft.toJson()),
        'status': status.name,
        'character_id': characterId,
        'created_at': msOf(createdAt),
        'resolved_at': resolvedAt == null ? null : msOf(resolvedAt!),
      };
}

Json _decode(Object? raw) {
  if (raw is Map) {
    return raw.map((Object? k, Object? v) => MapEntry(k.toString(), v));
  }
  if (raw is! String || raw.trim().isEmpty) return const <String, Object?>{};
  try {
    final Object? v = jsonDecode(raw);
    if (v is Map) return v.map((Object? k, Object? val) => MapEntry(k.toString(), val));
  } on FormatException {
    return const <String, Object?>{};
  }
  return const <String, Object?>{};
}

/// Tolerant parser for the model's ```cast block.
///
/// A malformed block yields an empty list instead of failing the turn: the
/// prose already committed and a bad cast suggestion is optional metadata.
class CastProposalParser {
  const CastProposalParser._();

  static List<CastProposalDraft> parse(String? block) {
    if (block == null || block.trim().isEmpty) return const <CastProposalDraft>[];
    final Object? decoded = _decodeLenient(block);
    final List<Object?> rawList;
    if (decoded is Map) {
      final Object? create = decoded['create'] ?? decoded['characters'] ?? decoded['cast'];
      if (create is! List) return const <CastProposalDraft>[];
      rawList = create;
    } else if (decoded is List) {
      rawList = decoded;
    } else {
      return const <CastProposalDraft>[];
    }
    final List<CastProposalDraft> out = <CastProposalDraft>[];
    for (final Object? entry in rawList) {
      final CastProposalDraft? draft = CastProposalDraft.fromJson(entry);
      if (draft != null) out.add(draft);
    }
    return out;
  }

  static Object? _decodeLenient(String raw) {
    String text = raw.trim();
    // Strip a wrapping fence if the caller passed the whole block.
    final RegExpMatch? fence = RegExp(r'```(?:cast|json)?\s*([\s\S]*?)```').firstMatch(text);
    if (fence != null) text = fence.group(1)!.trim();
    Object? tryDecode(String s) {
      try {
        return jsonDecode(s);
      } on FormatException {
        return null;
      }
    }

    Object? first = tryDecode(text);
    if (first != null) return first;
    // Repair trailing commas and simple single-quoted keys/strings.
    String repaired = text;
    if (!repaired.contains('"')) {
      repaired = repaired.replaceAll("'", '"');
    } else {
      repaired = repaired.replaceAllMapped(
        RegExp(r"(?<=[\{\[,:\s])'([^'\\]*)'"),
        (Match m) => '"${m.group(1)}"',
      );
    }
    repaired = repaired.replaceAllMapped(
      RegExp(r',\s*([}\]])'),
      (Match m) => m.group(1)!,
    );
    first = tryDecode(repaired);
    if (first != null) return first;
    // Last resort: take the outermost object/array substring.
    final int obj = repaired.indexOf('{');
    final int arr = repaired.indexOf('[');
    int start = -1;
    if (obj >= 0 && (arr < 0 || obj < arr)) start = obj;
    if (arr >= 0 && (obj < 0 || arr < obj)) start = arr;
    if (start < 0) return null;
    final String close = repaired[start] == '{' ? '}' : ']';
    final int end = repaired.lastIndexOf(close);
    if (end <= start) return null;
    return tryDecode(repaired.substring(start, end + 1));
  }
}

class CastProposalRejection {
  const CastProposalRejection({required this.code, required this.message, this.name = ''});

  final String code;
  final String message;
  final String name;
}

class CastValidationResult {
  const CastValidationResult({
    required this.accepted,
    required this.rejected,
    this.warnings = const <String>[],
  });

  final List<CastProposalDraft> accepted;
  final List<CastProposalRejection> rejected;
  final List<String> warnings;
}

/// Deterministic validation for cast proposals. Pure: no DB, no clock.
class CastProposalValidator {
  const CastProposalValidator._();

  static const int maxPerTurn = 2;
  static const int maxActiveCast = 50;
  static const int maxNameLength = 40;
  static const int maxRoleLength = 120;
  static const int maxPersonaLength = 2000;
  static const int maxAppearanceLength = 1000;
  static const int maxSpeechStyleLength = 500;
  static const int maxBackgroundLength = 2000;
  static const int maxListItems = 8;

  static CastValidationResult validate(
    List<CastProposalDraft> drafts, {
    required Iterable<Character> cast,
    required String prose,
    String personaName = '',
    String narratorName = '',
  }) {
    final List<CastProposalDraft> accepted = <CastProposalDraft>[];
    final List<CastProposalRejection> rejected = <CastProposalRejection>[];
    final List<String> warnings = <String>[];
    final Set<String> taken = <String>{};
    final int active = cast.where((Character c) => c.status == EntityStatus.active).length;

    void reserve(String raw) {
      final String key = raw.trim().toLowerCase();
      if (key.isNotEmpty) taken.add(key);
    }

    for (final Character c in cast) {
      reserve(c.name);
      for (final String a in c.aliases) {
        reserve(a);
      }
    }
    reserve(personaName);
    reserve(narratorName);

    final String squashedProse = _squash(prose);

    for (final CastProposalDraft raw in drafts) {
      final String name = raw.name.trim();
      String? code;
      String message = '';
      if (name.isEmpty) {
        code = 'empty_name';
        message = 'name is empty';
      } else if (name.length > maxNameLength) {
        code = 'name_too_long';
        message = 'name exceeds $maxNameLength characters';
      } else if (RegExp(r'[\r\n\t\x00-\x1F]').hasMatch(name)) {
        code = 'invalid_name';
        message = 'name contains control characters';
      } else if (taken.contains(name.toLowerCase())) {
        code = 'duplicate_character';
        message = '"$name" matches an existing character, alias, persona or narrator';
      } else if (accepted.length >= maxPerTurn) {
        code = 'over_limit';
        message = 'at most $maxPerTurn new characters per turn';
      } else if (active + accepted.length >= maxActiveCast) {
        code = 'cast_limit';
        message = 'world already has $active active characters (limit $maxActiveCast)';
      } else if (raw.evidence.trim().isEmpty) {
        code = 'missing_evidence';
        message = 'evidence is required';
      } else if (squashedProse.isNotEmpty &&
          !squashedProse.contains(_squash(raw.evidence))) {
        code = 'evidence_mismatch';
        message = 'evidence does not appear verbatim in the reply prose';
      }

      if (code != null) {
        rejected.add(CastProposalRejection(code: code, message: message, name: name));
        continue;
      }

      final List<String> aliases = raw.aliases
          .map((String e) => e.trim())
          .where((String e) => e.isNotEmpty && e.toLowerCase() != name.toLowerCase())
          .toSet()
          .take(maxListItems)
          .toList(growable: false);
      final List<String> goals = raw.goals
          .map((String e) => e.trim())
          .where((String e) => e.isNotEmpty)
          .take(maxListItems)
          .toList(growable: false);
      final CastProposalDraft cleaned = CastProposalDraft(
        name: name,
        role: _clip(raw.role, maxRoleLength),
        persona: _clip(raw.persona, maxPersonaLength),
        appearance: _clip(raw.appearance, maxAppearanceLength),
        speechStyle: _clip(raw.speechStyle, maxSpeechStyleLength),
        background: _clip(raw.background, maxBackgroundLength),
        goals: goals,
        aliases: aliases,
        importance: raw.importance.clamp(1, 5),
        reason: _clip(raw.reason, 400),
        evidence: _clip(raw.evidence, 400),
      );
      accepted.add(cleaned);
      reserve(cleaned.name);
      for (final String a in cleaned.aliases) {
        reserve(a);
      }
    }

    if (rejected.isNotEmpty) {
      warnings.addAll(rejected.map((CastProposalRejection r) => '${r.code}:${r.name}'));
    }
    return CastValidationResult(accepted: accepted, rejected: rejected, warnings: warnings);
  }

  static String _squash(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();

  static String _clip(String text, int max) {
    final String trimmed = text.trim();
    if (trimmed.length <= max) return trimmed;
    return trimmed.substring(0, max);
  }
}
