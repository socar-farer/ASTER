import '../domain/message.dart';
import '../domain/state_patch.dart';
import '../domain/story_state.dart';
import 'messages_dao.dart';
import 'state_dao.dart';
import 'turns_dao.dart';

/// Adapts [MessageDao] to the narrow write interface the commit path consumes.
class MessageDaoWriter implements MessageTransactionWriter {
  MessageDaoWriter(this.dao);

  final MessageDao dao;

  @override
  void writeMessages(List<Message> messages) => dao.insertAll(messages);
}

/// Adapts [StateDao] to the commit path.
class StateDaoWriter implements StateTransactionWriter {
  StateDaoWriter(this.dao);

  final StateDao dao;

  @override
  void writeSnapshot({
    required String id,
    required String storyId,
    required String branchId,
    required int version,
    required int seq,
    required StoryState state,
    required DateTime createdAt,
    String reason = 'turn',
    String? turnId,
  }) {
    dao.insertSnapshot(
      id: id,
      storyId: storyId,
      branchId: branchId,
      version: version,
      seq: seq,
      state: state,
      createdAt: createdAt,
      reason: reason,
      turnId: turnId,
    );
  }

  @override
  void writePatch({
    required String id,
    required String storyId,
    required String branchId,
    required StatePatch patch,
    required int baseRevision,
    required int resultRevision,
    required bool applied,
    required DateTime createdAt,
    List<PatchIssue> issues = const <PatchIssue>[],
    String? turnId,
  }) {
    dao.recordPatch(
      id: id,
      storyId: storyId,
      branchId: branchId,
      patch: patch,
      baseRevision: baseRevision,
      resultRevision: resultRevision,
      applied: applied,
      createdAt: createdAt,
      issues: issues,
      turnId: turnId,
    );
  }

  @override
  StoryState? latestAtOrBefore(String branchId, int seq) => dao.atSeq(branchId, seq);
}
