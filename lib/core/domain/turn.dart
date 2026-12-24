import 'dart:convert';

import 'common.dart';
import 'cast_proposal.dart';
import 'message.dart';
import 'state_patch.dart';
import 'story.dart';
import 'story_state.dart';

/// Lifecycle of one exchange: player input -> model output -> validated state.
///
/// The status exists because a turn is *not* atomic from the user's point of
/// view: text can stream in, then validation fails. Keeping intermediate states
/// explicit prevents the classic RP bug of "the prose said she left, but the
/// state still lists her in the room".
enum TurnStatus {
  drafting,
  validating,
  awaitingConfirmation,
  committing,
  committed,
  rejected,
  failed,
  cancelled,
}

/// One requested/produced exchange, stored so a crash mid-commit is recoverable
/// and so a retried request is idempotent.
class Turn {
  const Turn({
    required this.id,
    required this.storyId,
    required this.branchId,
    required this.baseVersion,
    required this.createdAt,
    required this.updatedAt,
    this.status = TurnStatus.drafting,
    this.playerMessageId,
    this.messageIds = const <String>[],
    this.requestId,
    this.promptTokens = 0,
    this.completionTokens = 0,
    this.ttftMs = 0,
    this.totalMs = 0,
    this.estimated = true,
    this.traceId,
    this.traceJson = '',
    this.patch = StatePatch.none,
    this.appliedPatch = false,
    this.failureKind,
    this.failureMessage,
    this.beatId,
    this.directiveNote = '',
    this.stateBeforeSnapshotId,
    this.meta = const <String, Object?>{},
  });

  final String id;
  final String storyId;
  final String branchId;

  /// Branch head version the turn started from (CAS token).
  final int baseVersion;

  final TurnStatus status;
  final String? playerMessageId;
  final List<String> messageIds;

  /// Idempotency key for the outbound request.
  final String? requestId;

  final int promptTokens;
  final int completionTokens;

  /// Time to first visible token and total turn duration, in milliseconds.
  /// Injectable clocks make tests deterministic (usually 0).
  final int ttftMs;
  final int totalMs;

  /// False when the numbers came from a reported `usage` block.
  final bool estimated;

  final String? traceId;

  /// Serialized `GenerationTrace.toJson()` for this turn. Kept as JSON text so
  /// the domain layer does not depend on the compiler; readers decode it with
  /// `GenerationTrace.fromJson(jsonDecode(turn.traceJson))`.
  final String traceJson;

  final StatePatch patch;
  final bool appliedPatch;
  final String? failureKind;
  final String? failureMessage;
  final String? beatId;
  final String directiveNote;
  final String? stateBeforeSnapshotId;
  final Json meta;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool get isTerminal =>
      status == TurnStatus.committed ||
      status == TurnStatus.rejected ||
      status == TurnStatus.failed ||
      status == TurnStatus.cancelled;

  Turn copyWith({
    TurnStatus? status,
    List<String>? messageIds,
    int? promptTokens,
    int? completionTokens,
    int? ttftMs,
    int? totalMs,
    bool? estimated,
    String? traceId,
    String? traceJson,
    StatePatch? patch,
    bool? appliedPatch,
    String? failureKind,
    String? failureMessage,
    String? beatId,
    bool clearBeatId = false,
    String? directiveNote,
    String? stateBeforeSnapshotId,
    bool clearStateBeforeSnapshotId = false,
    Json? meta,
    DateTime? updatedAt,
  }) {
    return Turn(
      id: id,
      storyId: storyId,
      branchId: branchId,
      baseVersion: baseVersion,
      status: status ?? this.status,
      playerMessageId: playerMessageId,
      messageIds: messageIds ?? this.messageIds,
      requestId: requestId,
      promptTokens: promptTokens ?? this.promptTokens,
      completionTokens: completionTokens ?? this.completionTokens,
      ttftMs: ttftMs ?? this.ttftMs,
      totalMs: totalMs ?? this.totalMs,
      estimated: estimated ?? this.estimated,
      traceId: traceId ?? this.traceId,
      traceJson: traceJson ?? this.traceJson,
      patch: patch ?? this.patch,
      appliedPatch: appliedPatch ?? this.appliedPatch,
      failureKind: failureKind ?? this.failureKind,
      failureMessage: failureMessage ?? this.failureMessage,
      beatId: clearBeatId ? null : (beatId ?? this.beatId),
      directiveNote: directiveNote ?? this.directiveNote,
      stateBeforeSnapshotId:
          clearStateBeforeSnapshotId ? null : (stateBeforeSnapshotId ?? this.stateBeforeSnapshotId),
      meta: meta ?? this.meta,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  static Turn fromRow(Row r) => Turn(
        id: r['id']! as String,
        storyId: r['story_id']! as String,
        branchId: r['branch_id']! as String,
        baseVersion: intOr(r['base_version'], 0),
        status: TurnStatus.values.firstWhere(
          (TurnStatus s) => s.name == r['status'],
          orElse: () => TurnStatus.drafting,
        ),
        playerMessageId: strOrNull(r['player_message_id']),
        messageIds: r['message_ids'] == null ? const <String>[] : _idsFrom(r['message_ids']),
        requestId: strOrNull(r['request_id']),
        promptTokens: intOr(r['prompt_tokens'], 0),
        completionTokens: intOr(r['completion_tokens'], 0),
        ttftMs: intOr(r['ttft_ms'], 0),
        totalMs: intOr(r['total_ms'], 0),
        estimated: intOr(r['estimated'], 1) != 0,
        traceId: strOrNull(r['trace_id']),
        traceJson: (r['trace_json'] as String?) ?? '',
        patch: r['patch'] == null ? StatePatch.none : _patchFrom(r['patch']),
        appliedPatch: intOr(r['applied_patch'], 0) != 0,
        failureKind: strOrNull(r['failure_kind']),
        failureMessage: strOrNull(r['failure_message']),
        beatId: strOrNull(r['beat_id']),
        directiveNote: (r['directive_note'] as String?) ?? '',
        stateBeforeSnapshotId: strOrNull(r['state_before_snapshot_id']),
        meta: r['meta'] is String ? _decodeJson(r['meta']! as String) : const <String, Object?>{},
        createdAt: dtOf(r['created_at'] as int?),
        updatedAt: dtOf(r['updated_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'story_id': storyId,
        'branch_id': branchId,
        'base_version': baseVersion,
        'status': status.name,
        'player_message_id': playerMessageId,
        'message_ids': _idsEncode(messageIds),
        'request_id': requestId,
        'prompt_tokens': promptTokens,
        'completion_tokens': completionTokens,
        'ttft_ms': ttftMs,
        'total_ms': totalMs,
        'estimated': estimated ? 1 : 0,
        'trace_id': traceId,
        'trace_json': traceJson,
        'patch': _patchEncode(patch),
        'applied_patch': appliedPatch ? 1 : 0,
        'failure_kind': failureKind,
        'failure_message': failureMessage,
        'beat_id': beatId,
        'directive_note': directiveNote,
        'state_before_snapshot_id': stateBeforeSnapshotId,
        'meta': jsonEncode(meta),
        'created_at': msOf(createdAt),
        'updated_at': msOf(updatedAt),
      };
}

/// Everything the commit decides on, in one immutable value.
class CommitRequest {
  const CommitRequest({
    required this.turnId,
    required this.storyId,
    required this.branchId,
    required this.expectedVersion,
    required this.requestId,
    required this.messages,
    required this.state,
    this.patch = StatePatch.none,
    this.locked = const LockedFacts.none(),
    this.prose = '',
    this.allowModelStateWrites = true,
    this.stateWriteMode = StateWriteMode.autoCommit,
    this.userConfirmed = false,
    this.payloadHash = '',
    this.proposals = const <CastProposal>[],
  });

  final String turnId;
  final String storyId;
  final String branchId;

  /// CAS precondition: the branch head the caller believes is current.
  final int expectedVersion;

  /// Idempotency key. Same key + same [payloadHash] replays; differing hash is
  /// a conflict.
  final String requestId;

  /// Messages to insert, already ordered by seq.
  final List<Message> messages;

  /// State the patch was validated against.
  final StoryState state;

  final StatePatch patch;
  final LockedFacts locked;

  /// The prose the patch's evidence spans must appear in.
  final String prose;

  final bool allowModelStateWrites;
  final StateWriteMode stateWriteMode;

  /// True once the user tapped "apply" on a confirm-mode patch.
  final bool userConfirmed;

  /// Digest of messages + patch, used to detect a reused request id.
  final String payloadHash;

  /// Pending cast proposals committed atomically with the reply (schema v10).
  /// A failed transaction must never leave an orphaned proposal.
  final List<CastProposal> proposals;
}

class PrecheckInputs {
  const PrecheckInputs({
    this.branch,
    this.story,
    this.existingRequestHash,
    this.turnAlreadyCommitted = false,
  });

  final Branch? branch;
  final Story? story;

  /// Hash previously stored for [CommitRequest.requestId], if any.
  final String? existingRequestHash;

  final bool turnAlreadyCommitted;
}

enum PrecheckCode {
  storyNotFound,
  branchNotFound,
  branchStoryMismatch,
  versionMismatch,
  requestConflict,
  turnAlreadyCommitted,
  patchInvalid,
  nothingToCommit,
  patchNeedsConfirmation,
}

sealed class PrecheckResult {
  const PrecheckResult();
}

/// Proceed with the transaction.
final class PrecheckPass extends PrecheckResult {
  const PrecheckPass({
    required this.nextVersion,
    required this.applyPatch,
    this.warnings = const <PatchIssue>[],
  });

  /// Version the branch head must move to (expectedVersion + 1).
  final int nextVersion;

  /// False when the transaction should store the patch as a proposal only.
  final bool applyPatch;

  final List<PatchIssue> warnings;
}

/// The request was already committed; return the stored result instead of
/// writing twice.
final class PrecheckReplay extends PrecheckResult {
  const PrecheckReplay(this.actualVersion);

  final int actualVersion;
}

/// Refuse the transaction. Nothing is written.
final class PrecheckBlock extends PrecheckResult {
  const PrecheckBlock(this.code, this.message,
      {this.issues = const <PatchIssue>[], this.actualVersion});

  final PrecheckCode code;
  final String message;
  final List<PatchIssue> issues;

  /// When the block is a version conflict, the head the caller should reload.
  final int? actualVersion;
}

/// Pure commit gate. No I/O: the database performs the atomic CAS afterwards
/// (`UPDATE branches SET head_version = head_version + 1 WHERE id = ? AND
/// head_version = ?`); this function decides *whether* to attempt it and *what*
/// the attempt means, which is where all the interesting failures live.
PrecheckResult precheckCommit(
  CommitRequest req,
  PrecheckInputs inputs, {
  PatchEngine engine = const PatchEngine(),
}) {
  final Story? story = inputs.story;
  if (story == null) {
    return const PrecheckBlock(PrecheckCode.storyNotFound, 'story no longer exists');
  }
  final Branch? branch = inputs.branch;
  if (branch == null) {
    return const PrecheckBlock(PrecheckCode.branchNotFound, 'branch no longer exists');
  }
  if (branch.storyId != req.storyId) {
    return const PrecheckBlock(
      PrecheckCode.branchStoryMismatch,
      'branch belongs to a different story',
    );
  }
  if (inputs.turnAlreadyCommitted) {
    return PrecheckBlock(
      PrecheckCode.turnAlreadyCommitted,
      'turn ${req.turnId} was already committed',
      actualVersion: branch.headVersion,
    );
  }
  if (req.expectedVersion != branch.headVersion) {
    return PrecheckBlock(
      PrecheckCode.versionMismatch,
      'branch head moved to ${branch.headVersion} while this turn was being generated',
      actualVersion: branch.headVersion,
    );
  }
  if (inputs.existingRequestHash != null) {
    if (inputs.existingRequestHash == req.payloadHash) {
      return PrecheckReplay(branch.headVersion);
    }
    return const PrecheckBlock(
      PrecheckCode.requestConflict,
      'request id was already used with different content',
    );
  }
  if (req.messages.isEmpty && req.patch.ops.isEmpty) {
    return const PrecheckBlock(
        PrecheckCode.nothingToCommit, 'turn produced no messages and no state change');
  }

  final PatchValidation validation = engine.validate(
    req.state,
    req.patch,
    locked: req.locked,
    prose: req.prose,
    source: req.patch.source,
  );
  if (!validation.ok) {
    return PrecheckBlock(
      PrecheckCode.patchInvalid,
      'state patch failed validation',
      issues: validation.issues,
    );
  }

  final bool modelWroteState = req.patch.ops.isNotEmpty && req.patch.source == PatchSource.model;
  if (modelWroteState && !req.allowModelStateWrites) {
    // Still commit the prose; keep the patch as a recorded proposal.
    return PrecheckPass(
      nextVersion: branch.headVersion + 1,
      applyPatch: false,
      warnings: <PatchIssue>[
        ...validation.warnings,
        const PatchIssue(
          severity: PatchSeverity.warning,
          code: 'writes_disabled',
          message: 'model state writes are disabled for this story; patch kept as a proposal',
        ),
      ],
    );
  }
  if (modelWroteState && req.stateWriteMode == StateWriteMode.confirm && !req.userConfirmed) {
    return PrecheckBlock(
      PrecheckCode.patchNeedsConfirmation,
      'state patch is waiting for confirmation',
      issues: validation.issues,
    );
  }

  return PrecheckPass(
    nextVersion: branch.headVersion + 1,
    applyPatch: req.patch.ops.isNotEmpty,
    warnings: validation.warnings,
  );
}

String _idsEncode(List<String> ids) => ids.join(',');

List<String> _idsFrom(Object? v) {
  if (v is String) return v.isEmpty ? const <String>[] : v.split(',');
  return const <String>[];
}

String _patchEncode(StatePatch p) {
  // Stored as its own JSON string so the row stays readable in exports.
  return p.ops.isEmpty ? '' : jsonEncode(p.toJson());
}

StatePatch _patchFrom(Object? v) {
  if (v is! String || v.isEmpty) return StatePatch.none;
  final Json j = _decodeJson(v);
  return j.isEmpty ? StatePatch.none : StatePatch.fromJson(j, defaultSource: PatchSource.model);
}

Json _decodeJson(String s) {
  try {
    final Object? v = jsonDecode(s);
    if (v is Map) return v.map((Object? k, Object? val) => MapEntry(k.toString(), val));
  } on FormatException {
    return <String, Object?>{};
  }
  return <String, Object?>{};
}
