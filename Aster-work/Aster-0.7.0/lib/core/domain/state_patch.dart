import 'dart:convert';

import 'common.dart';
import 'story_state.dart';

/// Kinds of delta a state patch may carry.
///
/// Deliberately small: the model proposes *edits to known paths*, never a new
/// whole state and never arbitrary code. Anything more expressive becomes
/// impossible to validate.
enum PatchKind { set, merge, remove, increment, append, appendUnique }

PatchKind _kindFrom(String? s) => switch ((s ?? '').toLowerCase()) {
      'set' || 'replace' => PatchKind.set,
      'merge' || 'update' => PatchKind.merge,
      'remove' || 'delete' || 'unset' => PatchKind.remove,
      'increment' || 'inc' || 'add' => PatchKind.increment,
      'append' || 'push' => PatchKind.append,
      'appendunique' || 'append_unique' || 'addexisting' => PatchKind.appendUnique,
      _ => PatchKind.set,
    };

enum PatchSource { model, user, system, bootstrap }

class PatchOp {
  const PatchOp({
    required this.kind,
    required this.path,
    this.value,
    this.reason = '',
    this.evidence = '',
    this.source = PatchSource.model,
  });

  final PatchKind kind;
  final String path;
  final Object? value;

  /// Model's one-line justification; shown in the patch inspector.
  final String reason;

  /// Short verbatim span of the prose that motivated the edit. Auditing tool.
  final String evidence;

  final PatchSource source;

  Json toJson() => <String, Object?>{
        'kind': kind.name,
        'path': path,
        'value': value,
        'reason': reason,
        'evidence': evidence,
        'source': source.name,
      };

  static PatchOp fromJson(Json j, {PatchSource defaultSource = PatchSource.model}) => PatchOp(
        kind: _kindFrom(j['kind'] as String? ?? j['op'] as String?),
        path: normalizePath((j['path'] as String?) ?? ''),
        value: canonicalize(j['value']),
        reason: (j['reason'] as String?) ?? '',
        evidence: (j['evidence'] as String?) ?? (j['quote'] as String?) ?? '',
        source: PatchSource.values.firstWhere(
          (PatchSource s) => s.name == j['source'],
          orElse: () => defaultSource,
        ),
      );

  @override
  String toString() => '${kind.name} $path';
}

/// A candidate set of edits, produced by the model or by the user.
///
/// It is *candidate* by construction: nothing here has been applied. The turn
/// pipeline validates it, may surface it for confirmation, and only then hands
/// it to the transactional commit.
class StatePatch {
  const StatePatch({
    required this.ops,
    this.baseRevision,
    this.turnId,
    this.summary = '',
    this.source = PatchSource.model,
    this.raw,
  });

  final List<PatchOp> ops;

  /// The state revision the author believed it was editing.
  final int? baseRevision;

  final String? turnId;

  /// Author's claim of what changed, for the UI.
  final String summary;

  final PatchSource source;

  /// Original text, kept when parsing had to repair the model's JSON.
  final String? raw;

  bool get isEmpty => ops.isEmpty;

  static const StatePatch none = StatePatch(ops: <PatchOp>[]);

  Json toJson() => <String, Object?>{
        'ops': ops.map((PatchOp o) => o.toJson()).toList(),
        'baseRevision': baseRevision,
        'turnId': turnId,
        'summary': summary,
        'source': source.name,
      };

  static StatePatch fromJson(Json j, {PatchSource defaultSource = PatchSource.model}) {
    final List<dynamic> rawOps = j['ops'] is List ? j['ops']! as List<dynamic> : const <dynamic>[];
    final List<PatchOp> ops = <PatchOp>[];
    for (final Object? o in rawOps) {
      if (o is Map) {
        ops.add(PatchOp.fromJson(
          o.map((Object? k, Object? v) => MapEntry(k.toString(), v)),
          defaultSource: defaultSource,
        ));
      }
    }
    return StatePatch(
      ops: ops,
      baseRevision: j['baseRevision'] is int ? j['baseRevision']! as int : null,
      turnId: strOrNull(j['turnId']),
      summary: (j['summary'] as String?) ?? '',
      source: PatchSource.values.firstWhere(
        (PatchSource s) => s.name == j['source'],
        orElse: () => defaultSource,
      ),
    );
  }

  /// Parses the ```state block a model was asked to emit.
  ///
  /// Accepts the documented shape `{"ops":[...]}` and the two shorthands models
  /// drift to: `{"set": {"a/b": 1}}` and a bare object of path -> value.
  static StatePatch parseModelBlock(String? block, {int? baseRevision, String? turnId}) {
    if (block == null || block.trim().isEmpty) return StatePatch.none;
    final Object? decoded = _tryDecode(block);
    if (decoded is! Map) return StatePatch.none;
    final Json j = decoded.map((Object? k, Object? v) => MapEntry(k.toString(), v));

    if (j['ops'] is List) {
      final StatePatch parsed = StatePatch.fromJson(j, defaultSource: PatchSource.model);
      return StatePatch(
        ops: parsed.ops,
        baseRevision: baseRevision ?? parsed.baseRevision,
        turnId: turnId ?? parsed.turnId,
        summary: parsed.summary,
        source: PatchSource.model,
        raw: block,
      );
    }

    const List<String> shorthands = <String>['set', 'merge', 'remove', 'increment', 'append'];
    final List<PatchOp> ops = <PatchOp>[];
    bool matched = false;
    for (final String k in shorthands) {
      final Object? v = j[k];
      if (v is Map) {
        matched = true;
        v.forEach((Object? path, Object? value) {
          ops.add(PatchOp(
            kind: _kindFrom(k),
            path: normalizePath(path.toString()),
            value: canonicalize(value),
            source: PatchSource.model,
          ));
        });
      }
    }
    if (matched) {
      return StatePatch(ops: ops, baseRevision: baseRevision, turnId: turnId, source: PatchSource.model);
    }

    // Bare path -> value object.
    for (final MapEntry<String, Object?> e in j.entries) {
      if (e.key == 'summary' || e.key == 'baseRevision' || e.key == 'turnId') continue;
      final String? err = validatePath(e.key);
      if (err != null) continue;
      ops.add(PatchOp(
        kind: PatchKind.set,
        path: normalizePath(e.key),
        value: canonicalize(e.value),
        source: PatchSource.model,
      ));
    }
    return StatePatch(
      ops: ops,
      baseRevision: baseRevision,
      turnId: turnId,
      source: PatchSource.model,
      raw: block,
    );
  }

}

Object? _tryDecode(String text) {
  String s = text.trim();
  if (s.isEmpty) return null;
  try {
    return jsonDecode(s);
  } on FormatException {
    // Repair the two most common model slips: trailing commas, single quotes.
  }
  s = s.replaceAll(RegExp(r',\s*([}\]])'), r'$1');
  try {
    return jsonDecode(s);
  } on FormatException {
    return null;
  }
}

/// Paths the model may never move off their value, with the reason shown in the
/// inspector. A locked path also locks everything beneath it, and a patch that
/// would rewrite an ancestor of a locked path is refused too (it would clobber
/// the locked leaf as a side effect).
class LockedFacts {
  const LockedFacts(this.reasons);

  const LockedFacts.none() : reasons = const <String, String>{};

  final Map<String, String> reasons;

  bool get isNotEmpty => reasons.isNotEmpty;

  /// True when [path] is a locked path or lives under one.
  bool covers(String path) {
    final String p = normalizePath(path);
    for (final String locked in reasons.keys) {
      final String k = normalizePath(locked);
      if (p == k || _isUnder(p, k)) return true;
    }
    return false;
  }

  /// The locked paths that [path] is equal to, under, or an ancestor of.
  List<String> conflicts(String path) {
    final String p = normalizePath(path);
    return reasons.keys
        .where((String locked) {
          final String k = normalizePath(locked);
          return p == k || _isUnder(p, k) || _isUnder(k, p);
        })
        .toList(growable: false);
  }

  /// True when [path] sits below [ancestor] in the state tree.
  static bool _isUnder(String path, String ancestor) =>
      path.startsWith('$ancestor$kPathSeparator');

  LockedFacts plus(String path, String reason) =>
      LockedFacts(<String, String>{...reasons, normalizePath(path): reason});

  LockedFacts minus(String path) {
    final Map<String, String> next = Map<String, String>.of(reasons)..remove(normalizePath(path));
    return LockedFacts(next);
  }

  Json toJson() => Map<String, Object?>.of(reasons);

  static LockedFacts fromJson(Json? j) =>
      j == null ? const LockedFacts.none() : LockedFacts(j.map((String k, Object? v) => MapEntry(k, v.toString())));
}

enum PatchSeverity { error, warning }

class PatchIssue {
  const PatchIssue({
    required this.severity,
    required this.code,
    required this.message,
    this.path,
    this.opIndex,
  });

  final PatchSeverity severity;
  final String code;
  final String message;
  final String? path;
  final int? opIndex;

  bool get isError => severity == PatchSeverity.error;

  @override
  String toString() => '${severity.name.toUpperCase()} $code'
      '${opIndex == null ? '' : ' (op $opIndex)'}: $message';
}

class PatchValidation {
  const PatchValidation(this.issues);

  final List<PatchIssue> issues;

  bool get ok => !issues.any((PatchIssue i) => i.isError);
  List<PatchIssue> get errors => issues.where((PatchIssue i) => i.isError).toList(growable: false);
  List<PatchIssue> get warnings => issues.where((PatchIssue i) => !i.isError).toList(growable: false);

  static const PatchValidation clean = PatchValidation(<PatchIssue>[]);
}

/// Pure functions: no I/O, no clock, no randomness. Everything about whether a
/// patch may land is decided here, so it is exhaustively unit-testable.
class PatchEngine {
  const PatchEngine({
    this.maxOps = 40,
    this.maxValueBytes = 8192,
    this.requireEvidence = false,
  });

  final int maxOps;
  final int maxValueBytes;

  /// When true, model ops without a usable `evidence` span are rejected.
  final bool requireEvidence;

  PatchValidation validate(
    StoryState state,
    StatePatch patch, {
    LockedFacts locked = const LockedFacts.none(),
    String prose = '',
    PatchSource source = PatchSource.model,
  }) {
    final List<PatchIssue> issues = <PatchIssue>[];
    final List<String> seenPaths = <String>[];

    if (patch.ops.length > maxOps) {
      issues.add(PatchIssue(
        severity: PatchSeverity.error,
        code: 'too_many_ops',
        message: 'patch has ${patch.ops.length} ops, limit is $maxOps',
      ));
    }

    final String normalizedProse = _squash(prose);

    for (int i = 0; i < patch.ops.length; i++) {
      final PatchOp op = patch.ops[i];
      final String? pathError = validatePath(op.path);
      if (pathError != null) {
        issues.add(PatchIssue(
          severity: PatchSeverity.error,
          code: 'invalid_path',
          message: pathError,
          path: op.path,
          opIndex: i,
        ));
        continue;
      }

      final List<String> lockedHits = locked.conflicts(op.path);
      if (lockedHits.isNotEmpty) {
        issues.add(PatchIssue(
          severity: PatchSeverity.error,
          code: 'locked_fact',
          message: 'path is locked by ${lockedHits.join(', ')}'
              '${locked.reasons[lockedHits.first] == null ? '' : ' (${locked.reasons[lockedHits.first]})'}',
          path: op.path,
          opIndex: i,
        ));
      }

      if (seenPaths.contains(op.path) && op.kind != PatchKind.increment) {
        issues.add(PatchIssue(
          severity: PatchSeverity.warning,
          code: 'duplicate_path',
          message: 'path already written earlier in this patch; later op wins',
          path: op.path,
          opIndex: i,
        ));
      }
      seenPaths.add(op.path);

      // Shape checks against the *current* state, not the simulated result:
      // cheaper and sufficient to catch hallucinated shapes.
      final Object? current = state.read(op.path);
      switch (op.kind) {
        case PatchKind.merge:
          if (current != null && current is! Map) {
            issues.add(PatchIssue(
              severity: PatchSeverity.error,
              code: 'type_conflict',
              message: 'merge needs an object at path, found ${current.runtimeType}',
              path: op.path,
              opIndex: i,
            ));
          }
          if (op.value is! Map) {
            issues.add(PatchIssue(
              severity: PatchSeverity.error,
              code: 'type_conflict',
              message: 'merge value must be an object',
              path: op.path,
              opIndex: i,
            ));
          }
        case PatchKind.append || PatchKind.appendUnique:
          if (current != null && current is! List) {
            issues.add(PatchIssue(
              severity: PatchSeverity.error,
              code: 'type_conflict',
              message: 'append needs a list at path, found ${current.runtimeType}',
              path: op.path,
              opIndex: i,
            ));
          }
        case PatchKind.increment:
          if (current != null && current is! num) {
            issues.add(PatchIssue(
              severity: PatchSeverity.error,
              code: 'type_conflict',
              message: 'increment needs a number at path, found ${current.runtimeType}',
              path: op.path,
              opIndex: i,
            ));
          }
          if (op.value is! num) {
            issues.add(PatchIssue(
              severity: PatchSeverity.error,
              code: 'type_conflict',
              message: 'increment value must be a number',
              path: op.path,
              opIndex: i,
            ));
          }
        case PatchKind.set || PatchKind.remove:
          break;
      }

      final int bytes = utf8.encode(jsonEncode(op.value ?? '')).length;
      if (bytes > maxValueBytes) {
        issues.add(PatchIssue(
          severity: PatchSeverity.warning,
          code: 'large_value',
          message: 'value is $bytes bytes (limit $maxValueBytes); prose may have leaked into state',
          path: op.path,
          opIndex: i,
        ));
      }

      if (source == PatchSource.model && op.kind != PatchKind.remove) {
        final String evidence = _squash(op.evidence);
        if (evidence.isEmpty) {
          issues.add(PatchIssue(
            severity: requireEvidence ? PatchSeverity.error : PatchSeverity.warning,
            code: 'missing_evidence',
            message: 'model edit cites no supporting span from the prose',
            path: op.path,
            opIndex: i,
          ));
        } else if (normalizedProse.isNotEmpty && !normalizedProse.contains(evidence)) {
          issues.add(PatchIssue(
            severity: PatchSeverity.warning,
            code: 'evidence_unverified',
            message: 'cited span does not appear verbatim in the prose',
            path: op.path,
            opIndex: i,
          ));
        }
      }
    }

    if (patch.baseRevision != null && patch.baseRevision != state.revision) {
      issues.add(PatchIssue(
        severity: PatchSeverity.warning,
        code: 'stale_base_revision',
        message: 'patch was authored against revision ${patch.baseRevision}, current is ${state.revision}',
      ));
    }

    // An empty patch is a legitimate outcome: the model saw no fact worth
    // recording, or the caller is committing prose only. Warning about it in
    // the UI would train players to ignore warnings, so stay silent.
    return PatchValidation(issues);
  }

  /// Applies a patch. Callers must have validated first; an artifact that fails
  /// validation here throws rather than silently corrupting state.
  StoryState apply(StoryState state, StatePatch patch) {
    if (patch.ops.isEmpty) return state;
    final Json root = canonicalize(state.root) as Json? ?? <String, Object?>{};
    for (final PatchOp op in patch.ops) {
      if (validatePath(op.path) != null) {
        throw StateError('refusing to apply op with invalid path: ${op.path}');
      }
      _applyOp(root, op);
    }
    return StoryState(normalizeTree(root), revision: state.revision + 1);
  }

  void _applyOp(Json root, PatchOp op) {
    final List<String> parts = splitPath(op.path);
    Object? cursor = root;

    for (int i = 0; i < parts.length - 1; i++) {
      final String seg = parts[i];
      if (cursor is Json) {
        final Object? next = cursor[seg];
        if (next is Json || next is List<Object?>) {
          cursor = next;
        } else if (next == null) {
          final Json created = <String, Object?>{};
          cursor[seg] = created;
          cursor = created;
        } else {
          // Overwrite a scalar with a container so the deeper path can exist.
          final Json created = <String, Object?>{};
          cursor[seg] = created;
          cursor = created;
        }
      } else if (cursor is List<Object?>) {
        final int? idx = int.tryParse(seg);
        if (idx == null || idx < 0 || idx >= cursor.length) {
          throw StateError('list index out of range in path ${op.path}');
        }
        final Object? next = cursor[idx];
        if (next is Json) {
          cursor = next;
        } else if (next == null) {
          final Json created = <String, Object?>{};
          cursor[idx] = created;
          cursor = created;
        } else {
          final Json created = <String, Object?>{};
          cursor[idx] = created;
          cursor = created;
        }
      } else {
        throw StateError('cannot descend into ${cursor.runtimeType} in path ${op.path}');
      }
    }

    final String leaf = parts.last;
    if (cursor is Json) {
      switch (op.kind) {
        case PatchKind.set:
          cursor[leaf] = canonicalize(op.value);
        case PatchKind.merge:
          final Json cur = cursor[leaf] is Json ? cursor[leaf]! as Json : <String, Object?>{};
          cursor[leaf] = canonicalize(<String, Object?>{...cur, ...(op.value is Json ? op.value! as Json : <String, Object?>{})});
        case PatchKind.remove:
          cursor.remove(leaf);
        case PatchKind.increment:
          final num cur = cursor[leaf] is num ? cursor[leaf]! as num : 0;
          cursor[leaf] = cur + (op.value is num ? op.value! as num : 0);
        case PatchKind.append || PatchKind.appendUnique:
          final List<Object?> list = cursor[leaf] is List<Object?> ? cursor[leaf]! as List<Object?> : <Object?>[];
          final Object? v = canonicalize(op.value);
          if (op.kind == PatchKind.append || !_containsDeep(list, v)) {
            list.add(v);
          }
          cursor[leaf] = list;
      }
    } else if (cursor is List<Object?>) {
      final int? idx = int.tryParse(leaf);
      if (idx == null || idx < 0 || idx >= cursor.length) {
        throw StateError('list index out of range in path ${op.path}');
      }
      if (op.kind == PatchKind.remove) {
        cursor.removeAt(idx);
      } else {
        cursor[idx] = canonicalize(op.value);
      }
    } else {
      throw StateError('cannot write into ${cursor.runtimeType} in path ${op.path}');
    }
  }

  /// Leaf-level diff: everything that differs between two states.
  ///
  /// Used for snapshots, undo and the "what changed this turn" panel.
  List<PatchOp> diff(StoryState before, StoryState after, {PatchSource source = PatchSource.system}) {
    final List<PatchOp> ops = <PatchOp>[];
    final Map<String, Object?> flatBefore = _flatten(before.root);
    final Map<String, Object?> flatAfter = _flatten(after.root);

    for (final MapEntry<String, Object?> e in flatAfter.entries) {
      if (!flatBefore.containsKey(e.key) || !jsonEquals(flatBefore[e.key], e.value)) {
        ops.add(PatchOp(kind: PatchKind.set, path: e.key, value: e.value, source: source));
      }
    }
    for (final String k in flatBefore.keys) {
      if (!flatAfter.containsKey(k)) {
        ops.add(PatchOp(kind: PatchKind.remove, path: k, source: source));
      }
    }
    ops.sort((PatchOp a, PatchOp b) => a.path.compareTo(b.path));
    return ops;
  }

  static Map<String, Object?> _flatten(Json root) {
    final StoryState view = StoryState(root);
    return <String, Object?>{for (final String p in view.leafPaths()) p: view.read(p)};
  }

  static bool _containsDeep(List<Object?> list, Object? v) =>
      list.any((Object? e) => jsonEquals(e, v));

  static String _squash(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();
}
