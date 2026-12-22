import '../domain/cast_proposal.dart';
import '../domain/common.dart';
import 'database.dart';

/// Persistence for AI-proposed cast members (schema v10).
class CharacterProposalDao {
  CharacterProposalDao(this.db);

  final AppDatabase db;

  void insert(CastProposal p) {
    final Row r = p.toRow();
    db.db.execute(
      'INSERT INTO character_proposals(id, story_id, branch_id, turn_id, message_id, payload_json, '
      'status, character_id, created_at, resolved_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        r['id'],
        r['story_id'],
        r['branch_id'],
        r['turn_id'],
        r['message_id'],
        r['payload_json'],
        r['status'],
        r['character_id'],
        r['created_at'],
        r['resolved_at'],
      ],
    );
  }

  CastProposal? byId(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM character_proposals WHERE id = ?', <Object?>[id]);
    return row == null ? null : CastProposal.fromRow(row);
  }

  List<CastProposal> pendingForStory(String storyId, {int limit = 20}) {
    final List<Map<String, Object?>> rows = db.query(
      "SELECT * FROM character_proposals WHERE story_id = ? AND status = 'pending' "
      'ORDER BY created_at ASC LIMIT ?',
      <Object?>[storyId, limit],
    );
    return rows.map(CastProposal.fromRow).toList(growable: false);
  }

  List<CastProposal> allForStory(String storyId, {int limit = 500}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM character_proposals WHERE story_id = ? ORDER BY created_at ASC LIMIT ?',
      <Object?>[storyId, limit],
    );
    return rows.map(CastProposal.fromRow).toList(growable: false);
  }

  List<CastProposal> forTurn(String turnId) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM character_proposals WHERE turn_id = ? ORDER BY created_at ASC',
      <Object?>[turnId],
    );
    return rows.map(CastProposal.fromRow).toList(growable: false);
  }

  void resolve(
    String id,
    CastProposalStatus status, {
    String? characterId,
    required DateTime at,
  }) {
    db.db.execute(
      'UPDATE character_proposals SET status = ?, character_id = COALESCE(?, character_id), '
      'resolved_at = ? WHERE id = ?',
      <Object?>[status.name, characterId, msOf(at), id],
    );
  }

  /// Dismisses every still-pending proposal produced by [turnIds] (undo).
  int dismissForTurns(Iterable<String> turnIds, DateTime at) {
    final List<String> ids = turnIds.where((String e) => e.isNotEmpty).toList(growable: false);
    if (ids.isEmpty) return 0;
    final String marks = List<String>.filled(ids.length, '?').join(', ');
    db.db.execute(
      "UPDATE character_proposals SET status = 'dismissed', resolved_at = ? "
      "WHERE status = 'pending' AND turn_id IN ($marks)",
      <Object?>[msOf(at), ...ids],
    );
    return db.db.updatedRows;
  }

  /// Dismisses pending proposals whose evidence no longer appears in the
  /// edited/swiped message. Returns the ids that were dismissed.
  List<String> dismissInvalidEvidence(
    String storyId,
    String branchId,
    String prose,
    DateTime at, {
    String? exceptTurnId,
    String? messageId,
  }) {
    final String squashed = prose.replaceAll(RegExp(r'\s+'), ' ').trim();
    final List<Map<String, Object?>> rows = db.query(
      "SELECT * FROM character_proposals WHERE story_id = ? AND status = 'pending' "
      'AND (branch_id = ? OR branch_id IS NULL)'
      '${messageId == null ? '' : ' AND message_id = ?'}',
      <Object?>[
        storyId,
        branchId,
        if (messageId != null) messageId,
      ],
    );
    final List<String> dismissed = <String>[];
    for (final Map<String, Object?> row in rows) {
      final CastProposal p = CastProposal.fromRow(row);
      if (exceptTurnId != null && p.turnId == exceptTurnId) continue;
      final String evidence = p.draft.evidence.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (evidence.isNotEmpty && squashed.contains(evidence)) continue;
      db.db.execute(
        "UPDATE character_proposals SET status = 'dismissed', resolved_at = ? WHERE id = ?",
        <Object?>[msOf(at), p.id],
      );
      dismissed.add(p.id);
    }
    return dismissed;
  }

  void clearCharacterReference(String characterId) {
    db.db.execute(
      'UPDATE character_proposals SET character_id = NULL WHERE character_id = ?',
      <Object?>[characterId],
    );
  }
}
