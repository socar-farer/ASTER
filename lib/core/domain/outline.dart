/// Story outline: a free-text plot plan split into ordered nodes the narrator
/// steers by. Authoring state, like narrative threads — the model may report a
/// node as done, but the user can always override.
library;

import 'common.dart';

enum OutlineNodeStatus { pending, done, skipped }

/// One ordered plot beat inside a story's outline.
class OutlineNode {
  const OutlineNode({
    required this.id,
    required this.storyId,
    required this.position,
    required this.createdAt,
    this.title = '',
    this.detail = '',
    this.status = OutlineNodeStatus.pending,
    this.completedSeq,
    this.worldRef = '',
    this.source = kOutlineSourceManual,
  });

  final String id;
  final String storyId;

  /// 0-based order inside the outline.
  final int position;
  final String title;
  final String detail;
  final OutlineNodeStatus status;

  /// Message seq of the reply that completed this node. Undo/swipe roll the
  /// completion back when they remove or replace that reply.
  final int? completedSeq;
  final DateTime createdAt;

  /// Which world-outline beat / constraint this node serves (empty = none).
  final String worldRef;

  /// `manual` / `ai` / `world` — provenance for UI badges and exports.
  final String source;

  bool get isOpen => status == OutlineNodeStatus.pending;

  OutlineNode copyWith({
    String? title,
    String? detail,
    int? position,
    OutlineNodeStatus? status,
    int? completedSeq,
    bool clearCompletedSeq = false,
    String? worldRef,
    String? source,
  }) =>
      OutlineNode(
        id: id,
        storyId: storyId,
        position: position ?? this.position,
        createdAt: createdAt,
        title: title ?? this.title,
        detail: detail ?? this.detail,
        status: status ?? this.status,
        completedSeq: clearCompletedSeq ? null : (completedSeq ?? this.completedSeq),
        worldRef: worldRef ?? this.worldRef,
        source: source ?? this.source,
      );

  static OutlineNode fromRow(Row r) => OutlineNode(
        id: r['id']! as String,
        storyId: r['story_id']! as String,
        position: intOr(r['position'], 0),
        createdAt: dtOf(r['created_at'] as int?),
        title: (r['title'] as String?) ?? '',
        detail: (r['detail'] as String?) ?? '',
        status: OutlineNodeStatus.values.firstWhere(
          (OutlineNodeStatus s) => s.name == r['status'],
          orElse: () => OutlineNodeStatus.pending,
        ),
        completedSeq: r['completed_seq'] as int?,
        worldRef: (r['world_ref'] as String?) ?? '',
        source: (r['source'] as String?)?.trim().isNotEmpty == true
            ? r['source']! as String
            : kOutlineSourceManual,
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'story_id': storyId,
        'position': position,
        'title': title,
        'detail': detail,
        'status': status.name,
        'completed_seq': completedSeq,
        'created_at': msOf(createdAt),
        'world_ref': worldRef,
        'source': source,
      };
}

const String kOutlineSourceManual = 'manual';
const String kOutlineSourceAi = 'ai';
const String kOutlineSourceWorld = 'world';

/// The outline header: the original free text plus the on/off switch. Nodes
/// live in their own table so completion can be rolled back per node.
class StoryOutline {
  const StoryOutline({
    required this.storyId,
    required this.updatedAt,
    this.text = '',
    this.enabled = true,
    this.minTurns = 0,
    this.maxTurns = 0,
  });

  final String storyId;
  final String text;
  final bool enabled;
  final DateTime updatedAt;

  /// Hard minimum replies a node must span before a model completion report is
  /// accepted (0 = no extra gate; the user's manual decision is always allowed).
  final int minTurns;

  /// Soft/hard warning threshold: replies spent on one pending node beyond this
  /// mark surface an overdue warning in prompts and UI (0 = unlimited).
  final int maxTurns;

  StoryOutline copyWith({
    String? text,
    bool? enabled,
    int? minTurns,
    int? maxTurns,
    DateTime? updatedAt,
  }) =>
      StoryOutline(
        storyId: storyId,
        text: text ?? this.text,
        enabled: enabled ?? this.enabled,
        minTurns: (minTurns ?? this.minTurns).clamp(0, 20),
        maxTurns: (maxTurns ?? this.maxTurns).clamp(0, 50),
        updatedAt: updatedAt ?? this.updatedAt,
      );

  static StoryOutline fromRow(Row r) => StoryOutline(
        storyId: r['story_id']! as String,
        text: (r['text'] as String?) ?? '',
        enabled: intOr(r['enabled'], 1) != 0,
        minTurns: intOr(r['min_turns'], 0).clamp(0, 20),
        maxTurns: intOr(r['max_turns'], 0).clamp(0, 50),
        updatedAt: dtOf(r['updated_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'story_id': storyId,
        'text': text,
        'enabled': enabled ? 1 : 0,
        'min_turns': minTurns.clamp(0, 20),
        'max_turns': maxTurns.clamp(0, 50),
        'updated_at': msOf(updatedAt),
      };
}