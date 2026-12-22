import 'dart:convert';

import '../domain/common.dart';
import '../domain/provider.dart';
import 'database.dart';

/// Provider profiles, per-story data grants and the outbound audit trail.
///
/// API keys never enter these tables: `providers.secret_ref` is a pointer into
/// the platform keychain (flutter_secure_storage), so a database copy — or an
/// unencrypted backup made before the user opts in — cannot leak credentials.
class ProviderDao {
  ProviderDao(this.db);

  final AppDatabase db;

  void upsert(ProviderProfile p, {DateTime? at}) {
    final Row r = p.toRow();
    final int now = msOf(at ?? DateTime.now().toUtc());
    db.db.execute(
      'INSERT INTO providers(id, name, kind, base_url, secret_ref, default_model, models, capabilities, '
      'timeout_ms, max_retries, context_window, enabled, extra_headers, comfy, last_checked_at, '
      'last_check_ok, created_at, updated_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET name = excluded.name, kind = excluded.kind, '
      'base_url = excluded.base_url, secret_ref = excluded.secret_ref, '
      'default_model = excluded.default_model, models = excluded.models, '
      'capabilities = excluded.capabilities, timeout_ms = excluded.timeout_ms, '
      'max_retries = excluded.max_retries, context_window = excluded.context_window, '
      'enabled = excluded.enabled, extra_headers = excluded.extra_headers, comfy = excluded.comfy, '
      'last_checked_at = excluded.last_checked_at, last_check_ok = excluded.last_check_ok, '
      'updated_at = excluded.updated_at',
      <Object?>[
        r['id'],
        r['name'],
        r['kind'],
        r['base_url'],
        r['secret_ref'],
        r['default_model'],
        r['models'],
        r['capabilities'],
        r['timeout_ms'],
        r['max_retries'],
        r['context_window'],
        r['enabled'],
        r['extra_headers'],
        r['comfy'],
        r['last_checked_at'],
        r['last_check_ok'],
        now,
        now,
      ],
    );
  }

  ProviderProfile? byId(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM providers WHERE id = ?', <Object?>[id]);
    return row == null ? null : ProviderProfile.fromRow(row);
  }

  List<ProviderProfile> all({bool enabledOnly = false}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM providers ${enabledOnly ? 'WHERE enabled = 1' : ''} ORDER BY name ASC',
    );
    return rows.map(ProviderProfile.fromRow).toList(growable: false);
  }

  void delete(String id) => db.db.execute('DELETE FROM providers WHERE id = ?', <Object?>[id]);

  void markChecked(String id, bool ok, DateTime at) {
    db.db.execute(
      'UPDATE providers SET last_checked_at = ?, last_check_ok = ? WHERE id = ?',
      <Object?>[msOf(at), ok ? 1 : 0, id],
    );
  }

  // ------------------------------------------------------------------ grants

  /// Full grant matrix for a story, keyed `providerId|category`.
  Map<String, bool> grants(String storyId) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT provider_id, category, allowed FROM provider_grants WHERE story_id = ?',
      <Object?>[storyId],
    );
    return <String, bool>{
      for (final Map<String, Object?> r in rows)
        '${r['provider_id']}|${r['category']}': intOr(r['allowed'], 0) != 0,
    };
  }

  bool isAllowed(String storyId, String providerId, DataCategory category) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT allowed FROM provider_grants WHERE story_id = ? AND provider_id = ? AND category = ?',
      <Object?>[storyId, providerId, category.name],
    );
    // Absent row means "never granted": the doc requires opt-in per category.
    return row != null && intOr(row['allowed'], 0) != 0;
  }

  /// The user's explicit decision, or null when no grant row exists.
  ///
  /// [isAllowed] flattens "no row" and "denied" into false, which is the right
  /// default for a standalone check but loses the distinction the app needs:
  /// a *denied* row must beat the new-install convenience allowance, while a
  /// *missing* row must not. Callers that layer defaults on top have to read
  /// this method instead.
  bool? explicitGrant(String storyId, String providerId, DataCategory category) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT allowed FROM provider_grants WHERE story_id = ? AND provider_id = ? AND category = ?',
      <Object?>[storyId, providerId, category.name],
    );
    if (row == null) return null;
    return intOr(row['allowed'], 0) != 0;
  }

  void setGrant(String storyId, String providerId, DataCategory category, bool allowed, DateTime at) {
    db.db.execute(
      'INSERT INTO provider_grants(story_id, provider_id, category, allowed, updated_at) '
      'VALUES(?, ?, ?, ?, ?) ON CONFLICT(story_id, provider_id, category) '
      'DO UPDATE SET allowed = excluded.allowed, updated_at = excluded.updated_at',
      <Object?>[storyId, providerId, category.name, allowed ? 1 : 0, msOf(at)],
    );
  }

  /// Revokes every category for a story/provider pair (e.g. provider removed).
  void clearGrants(String storyId, String providerId) {
    db.db.execute(
      'DELETE FROM provider_grants WHERE story_id = ? AND provider_id = ?',
      <Object?>[storyId, providerId],
    );
  }

  // ------------------------------------------------------------------- audit

  void audit(OutboundAudit a) {
    final Row r = a.toRow();
    db.db.execute(
      'INSERT INTO outbound_audit(id, story_id, provider_id, category, turn_id, estimated_tokens, '
      'model, destination, created_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        r['id'],
        r['story_id'],
        r['provider_id'],
        r['category'],
        r['turn_id'],
        r['estimated_tokens'],
        r['model'],
        r['destination'],
        r['created_at'],
      ],
    );
  }

  List<OutboundAudit> audits(String storyId, {int limit = 50}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM outbound_audit WHERE story_id = ? ORDER BY created_at DESC LIMIT ?',
      <Object?>[storyId, limit],
    );
    return rows.map(OutboundAudit.fromRow).toList(growable: false);
  }

  /// Debug helper: what a provider actually received, newest first.
  String auditSummary(String storyId) => jsonEncode(
        audits(storyId)
            .map((OutboundAudit a) => <String, Object?>{
                  'category': a.category.name,
                  'provider': a.providerId,
                  'tokens': a.estimatedTokens,
                  'model': a.model,
                })
            .toList(),
      );
}
