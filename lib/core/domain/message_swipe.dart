import 'dart:convert';

import 'common.dart';
import 'narrative_segments.dart';

/// One candidate rendering of an assistant message ("swipes").
///
/// A swipe owns not just its prose but the world state that prose implies:
/// [stateSnapshotId] points at the `state_snapshots` row this variant was
/// committed under. Switching swipes therefore switches the world state too,
/// which is the only way "what you read" and "what the world is" stay equal.
class MessageSwipe {
  const MessageSwipe({
    required this.id,
    required this.messageId,
    required this.branchId,
    required this.swipeIndex,
    required this.content,
    required this.createdAt,
    this.segments = const <NarrativeSegment>[],
    this.reasoning = '',
    this.statePatchId,
    this.stateSnapshotId,
    this.turnId,
    this.patchId,
    this.stateSnapshotSeq,
    this.meta = const <String, Object?>{},
  });

  final String id;
  final String messageId;
  final String branchId;

  /// 0-based slot. Slot 0 is the version the turn committed with.
  final int swipeIndex;

  final String content;
  final List<NarrativeSegment> segments;
  final String reasoning;

  final String? statePatchId;

  /// `state_snapshots.id` holding the StoryState for this candidate.
  final String? stateSnapshotId;
  final String? turnId;
  final String? patchId;
  final int? stateSnapshotSeq;
  final Json meta;
  final DateTime createdAt;

  String? get effectivePatchId => patchId ?? statePatchId;

  bool get rawProseAvailable => meta['rawProseAvailable'] == true;

  Json metaWithRawProseFlag(bool value) => <String, Object?>{...meta, 'rawProseAvailable': value};

  MessageSwipe copyWith({
    String? content,
    List<NarrativeSegment>? segments,
    String? reasoning,
    String? statePatchId,
    String? stateSnapshotId,
    String? turnId,
    String? patchId,
    bool clearPatchId = false,
    int? stateSnapshotSeq,
    bool clearStateSnapshotSeq = false,
    Json? meta,
  }) {
    return MessageSwipe(
      id: id,
      messageId: messageId,
      branchId: branchId,
      swipeIndex: swipeIndex,
      content: content ?? this.content,
      segments: segments ?? this.segments,
      reasoning: reasoning ?? this.reasoning,
      statePatchId: statePatchId ?? this.statePatchId,
      stateSnapshotId: stateSnapshotId ?? this.stateSnapshotId,
      turnId: turnId ?? this.turnId,
      patchId: clearPatchId ? null : (patchId ?? this.patchId),
      stateSnapshotSeq: clearStateSnapshotSeq ? null : (stateSnapshotSeq ?? this.stateSnapshotSeq),
      meta: meta ?? this.meta,
      createdAt: createdAt,
    );
  }

  static MessageSwipe fromRow(Row r) => MessageSwipe(
        id: r['id']! as String,
        messageId: r['message_id']! as String,
        branchId: r['branch_id']! as String,
        swipeIndex: intOr(r['swipe_index'], 0),
        content: (r['content'] as String?) ?? '',
        segments: segmentsFromJson(r['segments'] as String?),
        reasoning: (r['reasoning'] as String?) ?? '',
        statePatchId: strOrNull(r['state_patch_id']),
        stateSnapshotId: strOrNull(r['state_snapshot_id']),
        turnId: strOrNull(r['turn_id']),
        patchId: strOrNull(r['patch_id']),
        stateSnapshotSeq:
            r['state_snapshot_seq'] == null ? null : intOr(r['state_snapshot_seq'], 0),
        meta: r['meta'] is String ? _decode(r['meta']! as String) : const <String, Object?>{},
        createdAt: dtOf(r['created_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'message_id': messageId,
        'branch_id': branchId,
        'swipe_index': swipeIndex,
        'content': content,
        'segments': segmentsToJson(segments),
        'reasoning': reasoning,
        'state_patch_id': statePatchId,
        'state_snapshot_id': stateSnapshotId,
        'turn_id': turnId,
        'patch_id': patchId,
        'state_snapshot_seq': stateSnapshotSeq,
        'meta': jsonEncode(meta),
        'created_at': msOf(createdAt),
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
