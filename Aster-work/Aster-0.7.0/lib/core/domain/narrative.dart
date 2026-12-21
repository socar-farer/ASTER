import 'common.dart';

/// A long-running story line: the reason the next scene should happen at all.
///
/// Threads are *authoring* state, not model output. The model may suggest a beat
/// or a new thread, but only the app decides which thread is currently "hot",
/// and the compiler uses that to steer the prompt.
class NarrativeThread {
  const NarrativeThread({
    required this.id,
    required this.storyId,
    required this.title,
    required this.createdAt,
    this.branchId,
    this.summary = '',
    this.status = ThreadStatus.active,
    this.priority = 3,
    this.openedSeq,
    this.closedSeq,
    this.stakes = '',
    this.nextBeatHint = '',
    this.tags = const <String>[],
  });

  final String id;
  final String storyId;
  final String? branchId;
  final String title;
  final String summary;
  final ThreadStatus status;

  /// 1..5; higher wins when the compiler must drop threads to fit the budget.
  final int priority;

  final int? openedSeq;
  final int? closedSeq;

  /// What the player loses if this thread fails.
  final String stakes;

  /// One line of authorial intent for the next scene touching this thread.
  final String nextBeatHint;

  final List<String> tags;
  final DateTime createdAt;

  bool get isOpen => status == ThreadStatus.active || status == ThreadStatus.simmering;

  NarrativeThread copyWith({
    String? title,
    String? summary,
    ThreadStatus? status,
    int? priority,
    int? closedSeq,
    String? stakes,
    String? nextBeatHint,
    List<String>? tags,
  }) {
    return NarrativeThread(
      id: id,
      storyId: storyId,
      branchId: branchId,
      title: title ?? this.title,
      summary: summary ?? this.summary,
      status: status ?? this.status,
      priority: priority ?? this.priority,
      openedSeq: openedSeq,
      closedSeq: closedSeq ?? this.closedSeq,
      stakes: stakes ?? this.stakes,
      nextBeatHint: nextBeatHint ?? this.nextBeatHint,
      tags: tags ?? this.tags,
      createdAt: createdAt,
    );
  }

  static NarrativeThread fromRow(Row r) => NarrativeThread(
        id: r['id']! as String,
        storyId: r['story_id']! as String,
        branchId: strOrNull(r['branch_id']),
        title: (r['title'] as String?) ?? '',
        summary: (r['summary'] as String?) ?? '',
        status: ThreadStatus.values.firstWhere(
          (ThreadStatus s) => s.name == r['status'],
          orElse: () => ThreadStatus.active,
        ),
        priority: intOr(r['priority'], 3),
        openedSeq: r['opened_seq'] as int?,
        closedSeq: r['closed_seq'] as int?,
        stakes: (r['stakes'] as String?) ?? '',
        nextBeatHint: (r['next_beat_hint'] as String?) ?? '',
        tags: _tags(r['tags']),
        createdAt: dtOf(r['created_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'story_id': storyId,
        'branch_id': branchId,
        'title': title,
        'summary': summary,
        'status': status.name,
        'priority': priority,
        'opened_seq': openedSeq,
        'closed_seq': closedSeq,
        'stakes': stakes,
        'next_beat_hint': nextBeatHint,
        'tags': tags.join('\u0001'),
        'created_at': msOf(createdAt),
      };
}

enum ThreadStatus {
  /// Driving the current scene.
  active,

  /// Planted, not yet paying off.
  simmering,

  resolved,
  abandoned,
}

/// A single authored move inside a thread. Beats are the unit the continuity
/// checker reasons about ("you already had the payoff for this thread").
enum BeatKind { setup, pressure, twist, payoff, breather, consequence }

class NarrativeBeat {
  const NarrativeBeat({
    required this.id,
    required this.storyId,
    required this.threadId,
    required this.kind,
    required this.note,
    required this.seq,
    required this.createdAt,
    this.turnId,
  });

  final String id;
  final String storyId;
  final String threadId;
  final BeatKind kind;
  final String note;

  /// Message seq where the beat landed.
  final int seq;

  final String? turnId;
  final DateTime createdAt;

  static NarrativeBeat fromRow(Row r) => NarrativeBeat(
        id: r['id']! as String,
        storyId: r['story_id']! as String,
        threadId: r['thread_id']! as String,
        kind: BeatKind.values.firstWhere(
          (BeatKind k) => k.name == r['kind'],
          orElse: () => BeatKind.setup,
        ),
        note: (r['note'] as String?) ?? '',
        seq: intOr(r['seq'], 0),
        turnId: strOrNull(r['turn_id']),
        createdAt: dtOf(r['created_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'story_id': storyId,
        'thread_id': threadId,
        'kind': kind.name,
        'note': note,
        'seq': seq,
        'turn_id': turnId,
        'created_at': msOf(createdAt),
      };
}

/// Something happening away from the player, surfaced when its time comes.
class OffscreenEvent {
  const OffscreenEvent({
    required this.id,
    required this.storyId,
    required this.description,
    required this.dueSeq,
    required this.createdAt,
    this.resolved = false,
    this.threadId,
    this.actorId,
  });

  final String id;
  final String storyId;
  final String description;

  /// Becomes plausible after this message seq.
  final int dueSeq;

  final String? threadId;
  final String? actorId;
  final bool resolved;
  final DateTime createdAt;

  static OffscreenEvent fromRow(Row r) => OffscreenEvent(
        id: r['id']! as String,
        storyId: r['story_id']! as String,
        description: (r['description'] as String?) ?? '',
        dueSeq: intOr(r['due_seq'], 0),
        threadId: strOrNull(r['thread_id']),
        actorId: strOrNull(r['actor_id']),
        resolved: intOr(r['resolved'], 0) != 0,
        createdAt: dtOf(r['created_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'story_id': storyId,
        'description': description,
        'due_seq': dueSeq,
        'thread_id': threadId,
        'actor_id': actorId,
        'resolved': resolved ? 1 : 0,
        'created_at': msOf(createdAt),
      };
}

List<String> _tags(Object? v) {
  final String s = (v as String?) ?? '';
  return s.isEmpty ? const <String>[] : s.split('\u0001');
}
