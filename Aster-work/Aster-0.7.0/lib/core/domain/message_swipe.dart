import 'common.dart';
import 'narrative_segments.dart';

/// One candidate rendering of an assistant message.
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
  final DateTime createdAt;

  MessageSwipe copyWith({
    String? content,
    List<NarrativeSegment>? segments,
    String? reasoning,
    String? statePatchId,
    String? stateSnapshotId,
    String? turnId,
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
        'created_at': msOf(createdAt),
      };
}
