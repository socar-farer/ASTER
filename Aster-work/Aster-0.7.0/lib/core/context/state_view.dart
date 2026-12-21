import '../domain/state_patch.dart';
import '../domain/story_state.dart';

/// One addressable value in the story state, ready for display.
///
/// [path] is the canonical dotted path the model uses in patches, so the panel
/// can always answer "what would I have to write to change this?".
class StateLeaf {
  const StateLeaf({
    required this.path,
    required this.value,
    this.locked = false,
    this.inferred = false,
  });

  final String path;

  /// Raw value from the state tree (never a formatted string: the UI decides
  /// how to render it, and patches need the real type).
  final Object? value;

  /// True when a player pin forbids the model from moving this path.
  final bool locked;

  /// True when the value was inferred by the model rather than authored by the
  /// player. Purely a UI hint; the compiler treats both the same.
  final bool inferred;

  /// Human-readable form: numbers as-is, strings verbatim, lists joined with
  /// `、`, empty containers as `（空）`, absent values as `—`.
  String get text => formatStateValue(value);

  Map<String, Object?> toJson() => <String, Object?>{
        'path': path,
        'text': text,
        'locked': locked,
        'inferred': inferred,
      };
}

/// A named bucket of [StateLeaf]s: the unit the state panel groups by.
class StateGroup {
  const StateGroup({
    required this.key,
    required this.label,
    this.leaves = const <StateLeaf>[],
  });

  /// Stable identifier (`scene`, `characters`, `items`, `other`).
  final String key;

  /// Display label (`场景`, `角色`, `物品与事件`, `其它`).
  final String label;

  final List<StateLeaf> leaves;

  bool get isEmpty => leaves.isEmpty;

  int get count => leaves.length;

  Map<String, Object?> toJson() => <String, Object?>{
        'key': key,
        'label': label,
        'leaves': leaves.map((StateLeaf l) => l.toJson()).toList(),
      };
}

/// Group keys in display order. Fixed: the panel must not reorder itself when a
/// story happens to use different top-level keys this turn.
const List<String> kStateGroupOrder = <String>['scene', 'characters', 'items', 'other'];

/// Display labels for [kStateGroupOrder].
const Map<String, String> kStateGroupLabels = <String, String>{
  'scene': '场景',
  'characters': '角色',
  'items': '物品与事件',
  'other': '其它',
};

/// Which group a top-level state key belongs to.
///
/// Unknown top-level keys fall into `other` instead of being dropped: a state
/// tree is open-ended, and a silently hidden leaf is a fact the model is told
/// about but the player cannot see.
String stateGroupKeyOf(String topLevelKey) {
  switch (topLevelKey) {
    case 'scene':
      return 'scene';
    case 'npc':
    case 'characters':
      return 'characters';
    case 'inventory':
    case 'flags':
      return 'items';
  }
  return 'other';
}

/// Renders a state value the way the panel and the prompt both want to read it.
String formatStateValue(Object? value) {
  if (value == null) return '—';
  if (value is bool) return value ? '是' : '否';
  if (value is double) {
    // 10.0 is a number the author meant as 10; showing "10.0" reads like a bug.
    if (value == value.roundToDouble() && value.abs() < 1e15) return value.toInt().toString();
    return value.toString();
  }
  if (value is num || value is String) return value.toString();
  if (value is Iterable<Object?>) {
    if (value.isEmpty) return '（空）';
    return value.map(formatStateValue).join('、');
  }
  if (value is Map<String, Object?>) {
    if (value.isEmpty) return '（空）';
    final List<String> keys = value.keys.toList()..sort();
    return keys.map((String k) => '$k: ${formatStateValue(value[k])}').join('、');
  }
  return value.toString();
}

/// Flattens [state] into display groups.
///
/// Maps are flattened into `a.b` leaves; lists stay one leaf (a joined string
/// would lose the ability to patch an index, and a per-index leaf would explode
/// the panel for a long inventory). Within a group leaves are sorted by path so
/// the prompt prefix stays byte-stable between turns that change nothing.
///
/// [locks] marks leaves the model may not move; [inferredPaths] marks leaves the
/// model filled in rather than the player (a UI hint only).
List<StateGroup> groupState(
  StoryState state, {
  LockedFacts locks = const LockedFacts.none(),
  Set<String> inferredPaths = const <String>{},
}) {
  final Map<String, List<StateLeaf>> buckets = <String, List<StateLeaf>>{
    for (final String key in kStateGroupOrder) key: <StateLeaf>[],
  };

  final List<String> topKeys = state.root.keys.toList()..sort();
  for (final String topKey in topKeys) {
    final String groupKey = stateGroupKeyOf(topKey);
    _flattenInto(buckets[groupKey]!, state.root[topKey], topKey, locks, inferredPaths);
  }

  final List<StateGroup> out = <StateGroup>[];
  for (final String key in kStateGroupOrder) {
    final List<StateLeaf> leaves = buckets[key]!;
    if (leaves.isEmpty) continue;
    leaves.sort((StateLeaf a, StateLeaf b) => a.path.compareTo(b.path));
    out.add(StateGroup(key: key, label: kStateGroupLabels[key]!, leaves: leaves));
  }
  return out;
}

/// Alias kept for the panel code that was specified as `StateGroupify(...)`.
// ignore: non_constant_identifier_names
List<StateGroup> StateGroupify(
  StoryState state, {
  LockedFacts locks = const LockedFacts.none(),
  Set<String> inferredPaths = const <String>{},
}) =>
    groupState(state, locks: locks, inferredPaths: inferredPaths);

void _flattenInto(
  List<StateLeaf> out,
  Object? node,
  String path,
  LockedFacts locks,
  Set<String> inferredPaths,
) {
  if (node is Map<String, Object?>) {
    if (node.isEmpty) {
      out.add(_leaf(path, node, locks, inferredPaths));
      return;
    }
    final List<String> keys = node.keys.toList()..sort();
    for (final String k in keys) {
      _flattenInto(out, node[k], '$path$kPathSeparator$k', locks, inferredPaths);
    }
    return;
  }
  out.add(_leaf(path, node, locks, inferredPaths));
}

StateLeaf _leaf(String path, Object? value, LockedFacts locks, Set<String> inferredPaths) =>
    StateLeaf(
      path: path,
      value: value,
      locked: locks.covers(path),
      inferred: _coversAny(inferredPaths, path),
    );

bool _coversAny(Set<String> paths, String path) {
  for (final String raw in paths) {
    final String p = normalizePath(raw);
    if (p.isEmpty) continue;
    if (path == p || path.startsWith('$p$kPathSeparator')) return true;
  }
  return false;
}
