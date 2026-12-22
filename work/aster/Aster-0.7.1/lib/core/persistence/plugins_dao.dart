import 'dart:convert';

import '../domain/common.dart';
import '../domain/plugin.dart';
import 'database.dart';

/// Persistence for installed plugins, their private key-value store and their
/// bounded log. The package files live on disk; this table is the registry.
class PluginDao {
  PluginDao(this.db);

  final AppDatabase db;

  /// Monotonic suffix so two log lines written in the same clock tick never
  /// collide on the primary key (the clock is fixed in tests and can be coarse).
  int _logSeq = 0;

  void upsert(InstalledPlugin plugin) {
    db.db.execute(
      'INSERT INTO plugins(id, name, version, api_version, min_app_version, author, description, '
      'permissions, scope_type, scope_id, enabled, manifest, package_path, file_count, byte_size, '
      'last_error, installed_at, updated_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET name = excluded.name, version = excluded.version, '
      'api_version = excluded.api_version, min_app_version = excluded.min_app_version, '
      'author = excluded.author, description = excluded.description, '
      'permissions = excluded.permissions, scope_type = excluded.scope_type, '
      'scope_id = excluded.scope_id, enabled = excluded.enabled, manifest = excluded.manifest, '
      'package_path = excluded.package_path, file_count = excluded.file_count, '
      'byte_size = excluded.byte_size, last_error = excluded.last_error, '
      'updated_at = excluded.updated_at',
      <Object?>[
        plugin.id,
        plugin.name,
        plugin.version,
        plugin.manifest.apiVersion,
        plugin.manifest.minAppVersion,
        plugin.manifest.author,
        plugin.manifest.description,
        jsonEncode(plugin.manifest.permissions.map((PluginPermission p) => p.name).toList()),
        plugin.scope.name,
        plugin.scopeId,
        plugin.enabled ? 1 : 0,
        jsonEncode(plugin.manifest.toJson()),
        plugin.packagePath,
        plugin.fileCount,
        plugin.byteSize,
        plugin.lastError,
        msOf(plugin.installedAt),
        msOf(plugin.updatedAt),
      ],
    );
  }

  List<InstalledPlugin> all() {
    final List<Map<String, Object?>> rows =
        db.query('SELECT * FROM plugins ORDER BY installed_at DESC');
    return rows.map(_fromRow).toList(growable: false);
  }

  List<InstalledPlugin> enabled() => all().where((InstalledPlugin p) => p.enabled).toList();

  InstalledPlugin? byId(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM plugins WHERE id = ?', <Object?>[id]);
    return row == null ? null : _fromRow(row);
  }

  bool exists(String id) =>
      db.scalarInt('SELECT count(*) FROM plugins WHERE id = ?', <Object?>[id]) > 0;

  void setEnabled(String id, bool enabled, DateTime at) => db.db.execute(
        'UPDATE plugins SET enabled = ?, updated_at = ? WHERE id = ?',
        <Object?>[enabled ? 1 : 0, msOf(at), id],
      );

  void setScope(String id, PluginScope scope, String? scopeId, DateTime at) => db.db.execute(
        'UPDATE plugins SET scope_type = ?, scope_id = ?, updated_at = ? WHERE id = ?',
        <Object?>[scope.name, scopeId, msOf(at), id],
      );

  void setError(String id, String? error) => db.db.execute(
        'UPDATE plugins SET last_error = ? WHERE id = ?',
        <Object?>[error, id],
      );

  void delete(String id) => db.db.execute('DELETE FROM plugins WHERE id = ?', <Object?>[id]);

  // --------------------------------------------------------------- key/value

  String? kv(String pluginId, String key) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT value FROM plugin_kv WHERE plugin_id = ? AND key = ?',
      <Object?>[pluginId, key],
    );
    return row?['value'] as String?;
  }

  Map<String, String> kvAll(String pluginId) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT key, value FROM plugin_kv WHERE plugin_id = ?',
      <Object?>[pluginId],
    );
    return <String, String>{
      for (final Map<String, Object?> r in rows) (r['key'] as String): (r['value'] as String?) ?? '',
    };
  }

  void setKv(String pluginId, String key, String value, DateTime at) {
    // A plugin store is capped so a buggy plugin cannot grow the database
    // without bound.
    final int count = db.scalarInt(
      'SELECT count(*) FROM plugin_kv WHERE plugin_id = ?',
      <Object?>[pluginId],
    );
    if (count >= 200 && kv(pluginId, key) == null) {
      throw StateError('插件存储已满（最多 200 个键）');
    }
    if (value.length > 8000) {
      throw StateError('插件值超过 8000 字符上限');
    }
    db.db.execute(
      'INSERT INTO plugin_kv(plugin_id, key, value, updated_at) VALUES(?, ?, ?, ?) '
      'ON CONFLICT(plugin_id, key) DO UPDATE SET value = excluded.value, '
      'updated_at = excluded.updated_at',
      <Object?>[pluginId, key, value, msOf(at)],
    );
  }

  void deleteKv(String pluginId, String key) => db.db.execute(
        'DELETE FROM plugin_kv WHERE plugin_id = ? AND key = ?',
        <Object?>[pluginId, key],
      );

  // -------------------------------------------------------------------- logs

  void log(String pluginId, String level, String message, DateTime at) {
    final int ms = msOf(at);
    db.db.execute(
      'INSERT INTO plugin_logs(id, plugin_id, level, message, created_at) VALUES(?, ?, ?, ?, ?)',
      <Object?>[
        '$ms-${pluginId.hashCode}-${_logSeq++}',
        pluginId,
        level,
        message.length > 1000 ? message.substring(0, 1000) : message,
        ms,
      ],
    );
    db.db.execute(
      'DELETE FROM plugin_logs WHERE plugin_id = ? AND id NOT IN ('
      'SELECT id FROM plugin_logs WHERE plugin_id = ? ORDER BY created_at DESC LIMIT 200)',
      <Object?>[pluginId, pluginId],
    );
  }

  List<Map<String, Object?>> logs(String pluginId, {int limit = 50}) => db.query(
        'SELECT * FROM plugin_logs WHERE plugin_id = ? ORDER BY created_at DESC LIMIT ?',
        <Object?>[pluginId, limit],
      );

  void pruneLogs(String pluginId) => db.db.execute(
        'DELETE FROM plugin_logs WHERE plugin_id = ?',
        <Object?>[pluginId],
      );

  static InstalledPlugin _fromRow(Row r) {
    final String raw = (r['manifest'] as String?) ?? '{}';
    Map<String, Object?> json;
    try {
      final Object? decoded = jsonDecode(raw);
      json = decoded is Map
          ? decoded.map((Object? k, Object? v) => MapEntry(k.toString(), v))
          : <String, Object?>{};
    } on FormatException {
      json = <String, Object?>{};
    }
    final List<String> warnings = <String>[];
    final PluginManifest manifest =
        PluginManifest.fromJson(json, warnings: warnings) ??
            PluginManifest(
              id: (r['id'] as String?) ?? '',
              name: (r['name'] as String?) ?? '',
              version: (r['version'] as String?) ?? '0.0.0',
            );
    return InstalledPlugin(
      id: (r['id'] as String?) ?? '',
      name: (r['name'] as String?) ?? '',
      version: (r['version'] as String?) ?? '',
      manifest: manifest,
      enabled: intOr(r['enabled'], 0) != 0,
      scope: pluginScopeFrom(r['scope_type'] as String?),
      scopeId: strOrNull(r['scope_id']),
      installedAt: dtOf(r['installed_at'] as int?),
      updatedAt: dtOf(r['updated_at'] as int?),
      packagePath: (r['package_path'] as String?) ?? '',
      fileCount: intOr(r['file_count'], 0),
      byteSize: intOr(r['byte_size'], 0),
      lastError: (r['last_error'] as String?)?.trim().isEmpty == true
          ? null
          : r['last_error'] as String?,
    );
  }
}
