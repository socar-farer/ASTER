import 'dart:convert';

import 'common.dart';
import 'narrative_segments.dart';

/// Who authored a rendered message.
///
/// `system` messages are never shown in the transcript; `narrator` is scene
/// prose produced by the model on behalf of the world.
enum MessageRole { user, narrator, character, system }

/// What the message *is*. Kept separate from [MessageRole] so the transcript can
/// style a state note differently from dialogue without parsing text.
enum MessageKind { text, image, stateNote, summary, systemNote }

MessageRole _roleFrom(String? s) => MessageRole.values.firstWhere(
      (MessageRole r) => r.name == s,
      orElse: () => MessageRole.narrator,
    );

MessageKind _kindFrom(String? s) => MessageKind.values.firstWhere(
      (MessageKind k) => k.name == s,
      orElse: () => MessageKind.text,
    );

/// One immutable turn-visible message.
///
/// Ordering inside a branch is by [seq] (a dense, gap-free integer) rather than
/// by timestamp, because two messages of the same turn share a millisecond and
/// system clocks move backwards. Pagination is `WHERE branch_id=? AND seq<?`
/// over the unique index `(branch_id, seq)`.
class Message {
  const Message({
    required this.id,
    required this.storyId,
    required this.branchId,
    required this.seq,
    required this.role,
    required this.content,
    required this.createdAt,
    this.turnId,
    this.characterId,
    this.kind = MessageKind.text,
    this.imagePaths = const <String>[],
    this.version = 0,
    this.replyToId,
    this.edited = false,
    this.deleted = false,
    this.includeInPrompt = true,
    this.meta = const <String, Object?>{},
    this.segments = const <NarrativeSegment>[],
    this.activeSwipeIndex = 0,
    this.reasoning = '',
  });

  final String id;
  final String storyId;
  final String branchId;

  /// Dense position inside the branch, 1-based.
  final int seq;

  final MessageRole role;
  final MessageKind kind;
  final String content;

  /// Non-null when [role] is [MessageRole.character].
  final String? characterId;

  final List<String> imagePaths;

  /// Branch head version this message was committed under.
  final int version;

  /// The turn that produced this message (one turn can emit several).
  final String? turnId;

  final String? replyToId;

  /// True once a human edited the text; any derived artifact covering this
  /// message's seq becomes stale.
  final bool edited;

  final bool deleted;

  /// When false the message is display-only (e.g. an OOC aside) and is skipped
  /// by the context compiler.
  final bool includeInPrompt;

  final DateTime createdAt;
  final Json meta;

  /// Structured narration/dialogue split of [content]. Empty for messages that
  /// were never segmented (images, notes, and everything written by 0.1.0);
  /// readers fall back to [content] in that case.
  final List<NarrativeSegment> segments;

  /// Which candidate version of this message is on screen. The 0.2.0 swipe
  /// table stores the alternatives; this is the pointer the reader follows.
  final int activeSwipeIndex;

  /// Reasoning text returned by the provider (native `reasoning_content` or a
  /// `<think>` block). Display-only: never enters the prompt or the memory.
  final String reasoning;

  bool get isPlayer => role == MessageRole.user;
  bool get isVisible => !deleted && kind != MessageKind.systemNote;

  /// True when [content] is the untouched model prose rather than a rendering.
  bool get rawProseAvailable => meta['rawProseAvailable'] == true;

  /// Returns a copy of [meta] with [rawProseAvailable] set to [value].
  Json metaWithRawProseFlag(bool value) => <String, Object?>{...meta, 'rawProseAvailable': value};

  Message copyWith({
    String? content,
    MessageKind? kind,
    List<String>? imagePaths,
    bool? edited,
    bool? deleted,
    bool? includeInPrompt,
    Json? meta,
    List<NarrativeSegment>? segments,
    int? activeSwipeIndex,
    String? reasoning,
  }) {
    return Message(
      id: id,
      storyId: storyId,
      branchId: branchId,
      seq: seq,
      role: role,
      kind: kind ?? this.kind,
      content: content ?? this.content,
      characterId: characterId,
      imagePaths: imagePaths ?? this.imagePaths,
      version: version,
      turnId: turnId,
      replyToId: replyToId,
      edited: edited ?? this.edited,
      deleted: deleted ?? this.deleted,
      includeInPrompt: includeInPrompt ?? this.includeInPrompt,
      createdAt: createdAt,
      meta: meta ?? this.meta,
      segments: segments ?? this.segments,
      activeSwipeIndex: activeSwipeIndex ?? this.activeSwipeIndex,
      reasoning: reasoning ?? this.reasoning,
    );
  }

  /// Stable fingerprint of the payload, used for request-id deduplication.
  String get contentHash => '$id|$version|${content.length}';

  static Message fromRow(Row r) => Message(
        id: r['id']! as String,
        storyId: r['story_id']! as String,
        branchId: r['branch_id']! as String,
        seq: intOr(r['seq'], 0),
        role: _roleFrom(r['role'] as String?),
        kind: _kindFrom(r['kind'] as String?),
        content: (r['content'] as String?) ?? '',
        characterId: strOrNull(r['character_id']),
        imagePaths: r['image_paths'] is String
            ? _decodeList(r['image_paths']! as String)
            : const <String>[],
        version: intOr(r['version'], 0),
        turnId: strOrNull(r['turn_id']),
        replyToId: strOrNull(r['reply_to_id']),
        edited: intOr(r['edited'], 0) != 0,
        deleted: intOr(r['deleted'], 0) != 0,
        includeInPrompt: intOr(r['include_in_prompt'], 1) != 0,
        createdAt: dtOf(r['created_at'] as int?),
        meta: r['meta'] is String ? _decode(r['meta']! as String) : const <String, Object?>{},
        segments: segmentsFromJson(r['segments'] as String?),
        activeSwipeIndex: intOr(r['active_swipe_index'], 0),
        reasoning: (r['reasoning'] as String?) ?? '',
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'story_id': storyId,
        'branch_id': branchId,
        'seq': seq,
        'role': role.name,
        'kind': kind.name,
        'content': content,
        'character_id': characterId,
        'image_paths': jsonEncode(imagePaths),
        'version': version,
        'turn_id': turnId,
        'reply_to_id': replyToId,
        'edited': edited ? 1 : 0,
        'deleted': deleted ? 1 : 0,
        'include_in_prompt': includeInPrompt ? 1 : 0,
        'created_at': msOf(createdAt),
        'meta': jsonEncode(meta),
        'segments': segmentsToJson(segments),
        'active_swipe_index': activeSwipeIndex,
        'reasoning': reasoning,
      };
}

/// Previous text of an edited message. Kept so an edit is reversible and so the
/// transcript can show "edited at ..." without embedding history in rows.
class MessageRevision {
  const MessageRevision({
    required this.id,
    required this.messageId,
    required this.content,
    required this.createdAt,
    this.reason = '',
    this.editedBy = RevisionAuthor.user,
  });

  final String id;
  final String messageId;
  final String content;
  final DateTime createdAt;
  final String reason;
  final RevisionAuthor editedBy;

  static MessageRevision fromRow(Row r) => MessageRevision(
        id: r['id']! as String,
        messageId: r['message_id']! as String,
        content: (r['content'] as String?) ?? '',
        createdAt: dtOf(r['created_at'] as int?),
        reason: (r['reason'] as String?) ?? '',
        editedBy: RevisionAuthor.values.firstWhere(
          (RevisionAuthor a) => a.name == r['edited_by'],
          orElse: () => RevisionAuthor.user,
        ),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'message_id': messageId,
        'content': content,
        'created_at': msOf(createdAt),
        'reason': reason,
        'edited_by': editedBy.name,
      };
}

enum RevisionAuthor { user, model, system }

List<String> _decodeList(String raw) {
  try {
    final Object? v = jsonDecode(raw);
    if (v is List) return v.whereType<String>().toList(growable: false);
  } on FormatException {
    return const <String>[];
  }
  return const <String>[];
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
