import 'dart:convert';

import 'common.dart';

/// The story's structured truth, deliberately separate from prose.
///
/// Why a tree instead of columns: RP state is open-ended (a hundred settings, a
/// thousand flags), the model proposes *deltas*, and the UI must diff and undo
/// them. A canonical path-addressed JSON tree gives all three without a
/// migration per field. Typed accessors keep call sites honest.
///
/// Canonical form rules (enforced by [StoryState.normalize]):
///  * every node is `Map<String,Object?>`, `List<Object?>`, `String`, `num`,
///    `bool` or `null`;
///  * map keys are sorted (stable hashing / diffs);
///  * lists keep model order;
///  * nothing here may contain prose - prose lives in messages.
class StoryState {
  StoryState(this.root, {this.revision = 0});

  factory StoryState.empty() => StoryState(<String, Object?>{}, revision: 0);

  /// Canonical tree.
  final Json root;

  /// Monotonic; incremented once per committed patch set.
  final int revision;

  // ---------------------------------------------------------------- accessors

  Object? read(String path) {
    final List<String> parts = splitPath(path);
    Object? cur = root;
    for (final String p in parts) {
      if (cur is Map<String, Object?>) {
        if (!cur.containsKey(p)) return null;
        cur = cur[p];
      } else if (cur is List<Object?>) {
        final int? i = int.tryParse(p);
        if (i == null || i < 0 || i >= cur.length) return null;
        cur = cur[i];
      } else {
        return null;
      }
    }
    return cur;
  }

  String? readString(String path) {
    final Object? v = read(path);
    if (v == null) return null;
    if (v is String) return v;
    return v.toString();
  }

  int readInt(String path, [int fallback = 0]) {
    final Object? v = read(path);
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v) ?? fallback;
    return fallback;
  }

  double readDouble(String path, [double fallback = 0]) {
    final Object? v = read(path);
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v) ?? fallback;
    return fallback;
  }

  bool readBool(String path, [bool fallback = false]) {
    final Object? v = read(path);
    if (v is bool) return v;
    if (v is int) return v != 0;
    if (v is String) return v.toLowerCase() == 'true';
    return fallback;
  }

  List<Object?> readList(String path) {
    final Object? v = read(path);
    return v is List<Object?> ? v : const <Object?>[];
  }

  Json readMap(String path) {
    final Object? v = read(path);
    return v is Map<String, Object?> ? v : const <String, Object?>{};
  }

  bool has(String path) => read(path) != null;

  /// Every leaf path in the tree, e.g. `scene.weather`.
  List<String> leafPaths() {
    final List<String> out = <String>[];
    void walk(Object? node, String prefix) {
      if (node is Map<String, Object?>) {
        if (node.isEmpty && prefix.isNotEmpty) {
          out.add(prefix);
        }
        node.forEach((String k, Object? v) =>
            walk(v, prefix.isEmpty ? k : '$prefix$kPathSeparator$k'));
      } else if (node is List<Object?>) {
        if (node.isEmpty && prefix.isNotEmpty) {
          out.add(prefix);
        }
        for (int i = 0; i < node.length; i++) {
          walk(node[i], prefix.isEmpty ? '$i' : '$prefix$kPathSeparator$i');
        }
      } else {
        out.add(prefix);
      }
    }

    walk(root, '');
    out.sort();
    return out;
  }

  StoryState withRevision(int rev) => StoryState(root, revision: rev);

  StoryState copyWithRoot(Json newRoot) => StoryState(newRoot, revision: revision);

  Json toJson() => <String, Object?>{'revision': revision, 'root': root};

  String toJsonString() => jsonEncode(toJson());

  static StoryState fromJson(Json? j) {
    if (j == null || j.isEmpty) return StoryState.empty();
    final Object? r = j['root'];
    final int rev = intOr(j['revision'], 0);
    if (r is Map<String, Object?>) {
      return StoryState(normalizeTree(r), revision: rev);
    }
    if (r is String) {
      // Tolerate a double-encoded root (older exports).
      try {
        final Object? inner = jsonDecode(r);
        if (inner is Map) {
          return StoryState(
            normalizeTree(inner.map((Object? k, Object? v) => MapEntry(k.toString(), v))),
            revision: rev,
          );
        }
      } on FormatException {
        // fall through
      }
    }
    return StoryState.empty();
  }

  static StoryState fromString(String? raw) {
    if (raw == null || raw.isEmpty) return StoryState.empty();
    try {
      final Object? v = jsonDecode(raw);
      if (v is Map<String, Object?>) return fromJson(v);
    } on FormatException {
      // ignore
    }
    return StoryState.empty();
  }

  @override
  bool operator ==(Object other) =>
      other is StoryState && other.revision == revision && jsonEquals(other.root, root);

  @override
  int get hashCode => Object.hash(revision, jsonEncode(_sorted(root)).hashCode);

  @override
  String toString() => 'StoryState(rev=$revision, leaves=${leafPaths().length})';
}

/// Canonical path separator. Dotted paths (`scene.weather`) are what the model
/// is told to emit and what the UI shows; `/` is accepted on ingress purely as
/// a tolerance for hand-written patches.
const String kPathSeparator = '.';

/// A path is `a.b.c`; segments are `[A-Za-z0-9_-]+` (list indices are digits).
final RegExp kPathSegment = RegExp(r'^[A-Za-z0-9_\-]+$');

final RegExp _pathSplit = RegExp(r'[./]');

List<String> splitPath(String path) => path
    .split(_pathSplit)
    .where((String s) => s.isNotEmpty)
    .toList(growable: false);

String normalizePath(String path) => splitPath(path).join(kPathSeparator);

String? validatePath(String path) {
  if (path.trim().isEmpty) return 'path is empty';
  if (path.length != path.trim().length) return 'path must not have spaces at the ends';
  if (path.startsWith('.') || path.endsWith('.') || path.startsWith('/') || path.endsWith('/')) {
    return 'path must not start or end with a separator';
  }
  if (path.contains('..') || path.contains('//')) {
    return 'path contains an empty segment';
  }
  for (final String seg in splitPath(path)) {
    if (!kPathSegment.hasMatch(seg)) {
      return 'segment "$seg" must match [A-Za-z0-9_-]+';
    }
  }
  return null;
}

/// Canonicalizes a JSON-ish value parsed from Dart (maps may be `Map<dynamic,>`).
Object? canonicalize(Object? value, {int depth = 0}) {
  if (depth > 32) return null;
  if (value == null || value is String || value is bool || value is num) return value;
  if (value is Map) {
    final Json out = <String, Object?>{};
    final List<String> keys = value.keys.map((Object? k) => k.toString()).toList()..sort();
    for (final String k in keys) {
      out[k] = canonicalize(value[k], depth: depth + 1);
    }
    return out;
  }
  if (value is Iterable) {
    // Growable on purpose: patch application appends to lists in place. A
    // fixed-length copy here surfaces later as "Cannot add to a fixed-length
    // list" from deep inside the patch engine, far from this line.
    return value.map((Object? e) => canonicalize(e, depth: depth + 1)).toList();
  }
  // Unsupported object types are dropped rather than smuggled into SQLite.
  return value.toString();
}

Json normalizeTree(Json input) => canonicalize(input) as Json? ?? <String, Object?>{};

Json _sorted(Json m) => canonicalize(m) as Json? ?? <String, Object?>{};
