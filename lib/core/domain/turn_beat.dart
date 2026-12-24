import 'dart:convert';

import 'common.dart';

/// String status vocabulary shared by multi-speaker turn beats and their items.
class BeatStatus {
  BeatStatus._();

  static const String pending = 'pending';
  static const String running = 'running';
  static const String generating = 'generating';
  static const String committed = 'committed';
  static const String completed = 'completed';
  static const String failed = 'failed';
  static const String cancelled = 'cancelled';
  static const String interrupted = 'interrupted';

  /// Item-level state used briefly while a turn transaction is committing.
  static const String committing = 'committing';
}

/// One planned multi-speaker group-chat beat.
class TurnBeat {
  const TurnBeat({
    required this.id,
    required this.storyId,
    required this.branchId,
    required this.createdAt,
    required this.updatedAt,
    this.userMessageId,
    this.baseVersion = 0,
    this.status = BeatStatus.running,
    this.planJson = '{}',
    this.lastErrorKind,
    this.lastErrorMessage,
  });

  final String id;
  final String storyId;
  final String branchId;
  final String? userMessageId;
  final int baseVersion;
  final String status;
  final String planJson;
  final String? lastErrorKind;
  final String? lastErrorMessage;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// Speaker character ids recorded under `planJson['speakerIds']`.
  List<String> get speakerIds {
    try {
      final Object? decoded = jsonDecode(planJson);
      if (decoded is Map && decoded['speakerIds'] is List) {
        return (decoded['speakerIds']! as List).whereType<String>().toList(growable: false);
      }
    } on FormatException {
      // Malformed plan JSON degrades to no planned speakers.
    }
    return const <String>[];
  }

  TurnBeat copyWith({
    String? userMessageId,
    bool clearUserMessageId = false,
    int? baseVersion,
    String? status,
    String? planJson,
    String? lastErrorKind,
    String? lastErrorMessage,
    bool clearError = false,
    bool clearLastErrorKind = false,
    bool clearLastErrorMessage = false,
    DateTime? updatedAt,
  }) =>
      TurnBeat(
        id: id,
        storyId: storyId,
        branchId: branchId,
        userMessageId: clearUserMessageId ? null : (userMessageId ?? this.userMessageId),
        baseVersion: baseVersion ?? this.baseVersion,
        status: status ?? this.status,
        planJson: planJson ?? this.planJson,
        lastErrorKind:
            clearError || clearLastErrorKind ? null : (lastErrorKind ?? this.lastErrorKind),
        lastErrorMessage: clearError || clearLastErrorMessage
            ? null
            : (lastErrorMessage ?? this.lastErrorMessage),
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  static TurnBeat fromRow(Row r) => TurnBeat(
        id: r['id']! as String,
        storyId: r['story_id']! as String,
        branchId: r['branch_id']! as String,
        userMessageId: strOrNull(r['user_message_id']),
        baseVersion: intOr(r['base_version'], 0),
        status: (r['status'] as String?) ?? BeatStatus.running,
        planJson: (r['plan_json'] as String?) ?? '{}',
        lastErrorKind: strOrNull(r['last_error_kind']),
        lastErrorMessage: strOrNull(r['last_error_message']),
        createdAt: dtOf(r['created_at'] as int?),
        updatedAt: dtOf(r['updated_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'story_id': storyId,
        'branch_id': branchId,
        'user_message_id': userMessageId,
        'base_version': baseVersion,
        'status': status,
        'plan_json': planJson,
        'last_error_kind': lastErrorKind,
        'last_error_message': lastErrorMessage,
        'created_at': msOf(createdAt),
        'updated_at': msOf(updatedAt),
      };
}

/// One ordered speaker slot inside a [TurnBeat].
class TurnBeatItem {
  const TurnBeatItem({
    required this.id,
    required this.beatId,
    required this.position,
    required this.updatedAt,
    this.speakerCharacterId,
    this.speakerName = '',
    this.status = BeatStatus.pending,
    this.turnId,
    this.messageId,
    this.failureMessage,
  });

  final String id;
  final String beatId;
  final int position;
  final String? speakerCharacterId;
  final String speakerName;
  final String status;
  final String? turnId;
  final String? messageId;
  final String? failureMessage;
  final DateTime updatedAt;

  TurnBeatItem copyWith({
    String? speakerCharacterId,
    bool clearSpeakerCharacterId = false,
    String? speakerName,
    String? status,
    String? turnId,
    bool clearTurnId = false,
    String? messageId,
    bool clearMessageId = false,
    String? failureMessage,
    bool clearFailureMessage = false,
    DateTime? updatedAt,
  }) =>
      TurnBeatItem(
        id: id,
        beatId: beatId,
        position: position,
        speakerCharacterId:
            clearSpeakerCharacterId ? null : (speakerCharacterId ?? this.speakerCharacterId),
        speakerName: speakerName ?? this.speakerName,
        status: status ?? this.status,
        turnId: clearTurnId ? null : (turnId ?? this.turnId),
        messageId: clearMessageId ? null : (messageId ?? this.messageId),
        failureMessage: clearFailureMessage ? null : (failureMessage ?? this.failureMessage),
        updatedAt: updatedAt ?? this.updatedAt,
      );

  static TurnBeatItem fromRow(Row r) => TurnBeatItem(
        id: r['id']! as String,
        beatId: r['beat_id']! as String,
        position: intOr(r['position'], 0),
        speakerCharacterId: strOrNull(r['speaker_character_id']),
        speakerName: (r['speaker_name'] as String?) ?? '',
        status: (r['status'] as String?) ?? BeatStatus.pending,
        turnId: strOrNull(r['turn_id']),
        messageId: strOrNull(r['message_id']),
        failureMessage: strOrNull(r['failure_message']),
        updatedAt: dtOf(r['updated_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'beat_id': beatId,
        'position': position,
        'speaker_character_id': speakerCharacterId,
        'speaker_name': speakerName,
        'status': status,
        'turn_id': turnId,
        'message_id': messageId,
        'failure_message': failureMessage,
        'updated_at': msOf(updatedAt),
      };
}
