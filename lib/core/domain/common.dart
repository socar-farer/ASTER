/// Small shared building blocks for the domain layer.
///
/// Entities are immutable value objects with explicit `fromRow` / `toRow`
/// mapping instead of reflection or code generation. That keeps the mapping
/// auditable (no hidden coercion) and the build codegen-free.
library;

typedef Row = Map<String, Object?>;
typedef Json = Map<String, Object?>;

enum EntityStatus { active, archived, deleted }

EntityStatus statusFrom(String? raw) => switch (raw) {
      'archived' => EntityStatus.archived,
      'deleted' => EntityStatus.deleted,
      _ => EntityStatus.active,
    };

const Map<EntityStatus, String> kStatusName = <EntityStatus, String>{
  EntityStatus.active: 'active',
  EntityStatus.archived: 'archived',
  EntityStatus.deleted: 'deleted',
};

/// Epoch millis <-> DateTime (always UTC internally).
int msOf(DateTime t) => t.toUtc().millisecondsSinceEpoch;

DateTime dtOf(int? ms) =>
    DateTime.fromMillisecondsSinceEpoch(ms ?? 0, isUtc: true);

String? strOrNull(Object? v) => v is String && v.isNotEmpty ? v : null;

int intOr(Object? v, int fallback) => v is int ? v : (v is num ? v.toInt() : fallback);

List<String> stringsOf(Object? v) {
  if (v is List) {
    return v.whereType<String>().toList(growable: false);
  }
  return const <String>[];
}

/// Deep, order-independent equality for JSON-like trees.
bool jsonEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final Object? k in a.keys) {
      if (!b.containsKey(k)) return false;
      if (!jsonEquals(a[k], b[k])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (!jsonEquals(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is num && b is num) return a == b;
  return a == b;
}
