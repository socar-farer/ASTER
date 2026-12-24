/// SillyTavern world info ("lorebook") model and JSON codec.
///
/// Pure Dart: no Flutter imports, no extra dependencies. Parsing is
/// deliberately tolerant — real exports contain missing fields, numeric
/// strings and unexpected types, and one bad entry must not poison the book.
library;

import 'dart:convert';

/// Where a triggered entry is injected. Matches SillyTavern's string positions;
/// the numeric legacy form (0..4) is mapped by [parseLoreEntry].
const String kLorePositionBeforeChar = 'before_char';
const String kLorePositionAfterChar = 'after_char';
const String kLorePositionBeforeAuthorsNote = 'before_authors_note';
const String kLorePositionAfterAuthorsNote = 'after_authors_note';
const String kLorePositionAtDepth = 'at_depth';

const Map<int, String> _positionByLegacy = <int, String>{
  0: kLorePositionBeforeChar,
  1: kLorePositionAfterChar,
  2: kLorePositionBeforeAuthorsNote,
  3: kLorePositionAfterAuthorsNote,
  4: kLorePositionAtDepth,
};

const Map<String, int> _legacyByPosition = <String, int>{
  kLorePositionBeforeChar: 0,
  kLorePositionAfterChar: 1,
  kLorePositionBeforeAuthorsNote: 2,
  kLorePositionAfterAuthorsNote: 3,
  kLorePositionAtDepth: 4,
};

/// One lorebook entry.
///
/// Names mirror the SillyTavern JSON so a raw payload can be read in a
/// debugger without a translation table.
class TavernLoreEntry {
  const TavernLoreEntry({
    this.keys = const <String>[],
    this.secondaryKeys = const <String>[],
    this.content = '',
    this.name,
    this.enabled = true,
    this.constant = false,
    this.insertionOrder = 100,
    this.priority = 10,
    this.probability = 100,
    this.position = kLorePositionBeforeChar,
    this.depth = 4,
    this.recursive = true,
    this.selective = true,
    this.selectiveLogic = 0,
    this.caseSensitive = false,
    this.matchWholeWords = false,
    this.worldview = false,
    this.useRegex = false,
    this.injectionRole = 'system',
    this.budgetProtected = false,
  });

  /// Primary trigger keywords.
  final List<String> keys;

  /// Secondary (AND) keywords; empty means the entry only needs a primary hit.
  final List<String> secondaryKeys;

  final String content;

  /// The entry's title, stored as `comment` in world info files.
  final String? name;

  final bool enabled;

  /// Always injected, regardless of keywords.
  final bool constant;

  /// SillyTavern `order` (world info) / `insertion_order` (character book).
  /// Both keys parse into this field; export writes both `'order'` and
  /// `'insertion_order'` with this value. Lower values inject earlier within a
  /// slot in structured compilation.
  final int insertionOrder;

  /// Aster extension column `lore_entries.priority` (ST world info has no
  /// standard `priority` field). Read from `priority` when present (default 10),
  /// exported as `'priority'`. `writeLoreEntries` persists `insertionOrder` to
  /// `insertion_order` and `priority` to `priority`. In the lore editor both
  /// are kept in sync from the single "insertion order / priority" input.
  final int priority;

  /// 0..100; the entry fires only that often (SillyTavern's `prob`).
  final int probability;

  /// One of the `kLorePosition*` constants.
  final String position;

  /// Scan depth for [kLorePositionAtDepth]; ignored for other positions.
  final int depth;

  /// Whether the entry may trigger other entries.
  final bool recursive;

  /// Whether [secondaryKeys] participate in matching (`selective`).
  final bool selective;

  /// 0 = AND ANY, 1 = NOT ALL, 2 = NOT ANY, 3 = AND ALL
  /// (SillyTavern `selectiveLogic`).
  final int selectiveLogic;

  final bool caseSensitive;
  final bool matchWholeWords;

  /// Marks the world's pinned overall-setting entry (Aster extension). It
  /// round-trips through `extensions.aster_worldview` without affecting other
  /// consumers of SillyTavern world info.
  final bool worldview;

  /// Explicit regex-keys flag (`use_regex` / `useRegex` / `regex`). Keys written
  /// in `/pattern/i` form are also matched as regex by the scanner even when
  /// this flag is false, and are preserved verbatim so `/.../` flags survive.
  final bool useRegex;

  /// Injection message role (`system`, `user` or `assistant`) from
  /// `injection_role` / `injectionRole` / `role` (top-level or `extensions`).
  final String injectionRole;

  /// Aster extension: exempt this entry from lore budget trimming.
  final bool budgetProtected;
}

/// A parsed world info file: an optional display name plus its entries.
class TavernWorldInfo {
  const TavernWorldInfo({this.name, this.entries = const <TavernLoreEntry>[]});

  final String? name;
  final List<TavernLoreEntry> entries;

  bool get isEmpty => entries.isEmpty;
}

/// Parses a world info JSON document.
///
/// Accepts both SillyTavern shapes — `{"entries": {"0": {...}}}` and
/// `{"entries": [...]}` — and a bare character-book object. Returns null only
/// when the text is not a JSON object at all; malformed *entries* are skipped
/// with a warning instead of failing the whole book.
TavernWorldInfo? parseWorldInfoJson(String jsonText, {List<String>? warnings}) {
  final Object? decoded = _decodeJson(jsonText);
  if (decoded is! Map<String, Object?>) {
    warnings?.add('world info: JSON root is not an object');
    return null;
  }

  final String? name =
      _stringOf(decoded['name']) ?? _stringOf(_mapOf(decoded['originalData'])['name']);
  final Object? rawEntries = decoded['entries'];
  final List<TavernLoreEntry> entries;
  if (rawEntries == null) {
    // Some exports are a bare keyed entry map (no "entries" wrapper).
    if (_looksLikeEntryMap(decoded)) {
      entries = parseLoreEntries(decoded, warnings: warnings);
    } else {
      entries = const <TavernLoreEntry>[];
    }
  } else {
    entries = parseLoreEntries(rawEntries, warnings: warnings);
  }

  if (!_looksLikeEntryMap(decoded) && rawEntries == null) {
    warnings?.add('world info: document has no "entries" field');
  }
  return TavernWorldInfo(name: name, entries: entries);
}

/// Parses a single entry. Returns null when [raw] is not a JSON object, so a
/// mixed list of valid and garbage entries degrades to the valid ones.
TavernLoreEntry? parseLoreEntry(Object? raw, {List<String>? warnings}) {
  if (raw is! Map<String, Object?>) {
    warnings?.add('world info: skipped a non-object entry');
    return null;
  }
  final Map<String, Object?> ext = _mapOf(raw['extensions'] ?? raw['extra']);
  Object? pick(List<String> keys) {
    for (final String key in keys) {
      if (raw.containsKey(key) && raw[key] != null) return raw[key];
    }
    for (final String key in keys) {
      if (ext.containsKey(key) && ext[key] != null) return ext[key];
    }
    return null;
  }

  final bool? enabledFlag = _boolOf(pick(<String>['enabled']));
  final bool disabled = _boolOf(pick(<String>['disable'])) ?? false;
  final bool? useProbability = _boolOf(pick(<String>['useProbability', 'use_probability']));
  final int rawProbability =
      (_intOf(pick(<String>['probability', 'prob'])) ?? 100).clamp(0, 100).toInt();
  final int probability = useProbability == false ? 100 : rawProbability;
  final bool? excludeRecursion = _boolOf(pick(<String>['exclude_recursion', 'excludeRecursion']));
  final bool? explicitRecursive = _boolOf(pick(<String>['recursive']));

  return TavernLoreEntry(
    keys: _stringListOf(pick(<String>['key', 'keys'])),
    secondaryKeys: _stringListOf(
      pick(<String>['keysecondary', 'keySecondary', 'secondary_keys', 'secondaryKeys']),
    ),
    content: _stringOf(pick(<String>['content'])) ?? '',
    name: _stringOf(pick(<String>['comment', 'name'])),
    enabled: enabledFlag ?? !disabled,
    constant: _boolOf(pick(<String>['constant'])) ?? false,
    insertionOrder: _firstInt(
      raw,
      ext,
      <String>['order', 'insertion_order', 'insertionOrder'],
      100,
    ),
    priority: _intOf(pick(<String>['priority'])) ?? 10,
    probability: probability,
    position: _positionOf(pick(<String>['position'])),
    depth: _intOf(pick(<String>['depth'])) ?? 4,
    recursive: explicitRecursive ?? !(excludeRecursion ?? false),
    selective: _boolOf(pick(<String>['selective'])) ?? true,
    selectiveLogic: _selectiveLogicOf(pick(<String>['selectiveLogic', 'selective_logic'])),
    caseSensitive: _boolOf(pick(<String>['caseSensitive', 'case_sensitive'])) ?? false,
    matchWholeWords: _boolOf(pick(<String>['matchWholeWords', 'match_whole_words'])) ?? false,
    worldview: _boolOf(pick(<String>['aster_worldview', 'worldview'])) ?? false,
    useRegex: _boolOf(pick(<String>['use_regex', 'useRegex', 'regex'])) ?? false,
    injectionRole: _roleOf(pick(<String>['injection_role', 'injectionRole', 'role'])),
    budgetProtected: _boolOf(pick(<String>['budget_protected', 'budgetProtected'])) ?? false,
  );
}

/// Parses the `entries` payload in either its keyed-object or list form.
///
/// Keyed objects are ordered numerically when their keys look like indices,
/// because JSON object order is not something we want to depend on.
List<TavernLoreEntry> parseLoreEntries(Object? raw, {List<String>? warnings}) {
  final List<TavernLoreEntry> entries = <TavernLoreEntry>[];
  if (raw is List<Object?>) {
    for (final Object? item in raw) {
      final TavernLoreEntry? entry = parseLoreEntry(item, warnings: warnings);
      if (entry != null) entries.add(entry);
    }
    return entries;
  }
  if (raw is Map<String, Object?>) {
    final List<String> keys = raw.keys.toList()..sort(_compareEntryKeys);
    for (final String key in keys) {
      final TavernLoreEntry? entry = parseLoreEntry(raw[key], warnings: warnings);
      if (entry != null) entries.add(entry);
    }
    return entries;
  }
  warnings?.add('world info: "entries" is neither a list nor an object');
  return entries;
}

/// Re-exports a world info document in SillyTavern's keyed-object form.
///
/// The output round-trips through [parseWorldInfoJson] without losing any
/// field this model carries.
String exportWorldInfoJson(TavernWorldInfo info) {
  final Map<String, Object?> entries = <String, Object?>{};
  for (int i = 0; i < info.entries.length; i++) {
    final TavernLoreEntry entry = info.entries[i];
    entries['$i'] = <String, Object?>{
      'key': entry.keys,
      'keysecondary': entry.secondaryKeys,
      'content': entry.content,
      'comment': entry.name,
      'disable': !entry.enabled,
      'constant': entry.constant,
      'selective': entry.selective,
      'selectiveLogic': entry.selectiveLogic,
      'order': entry.insertionOrder,
      'insertion_order': entry.insertionOrder,
      'priority': entry.priority,
      'use_regex': entry.useRegex,
      'injection_role': entry.injectionRole,
      'budget_protected': entry.budgetProtected,
      'prob': entry.probability,
      'probability': entry.probability,
      'useProbability': entry.probability < 100,
      'position': _legacyByPosition[entry.position] ?? 0,
      'depth': entry.depth,
      'exclude_recursion': !entry.recursive,
      'caseSensitive': entry.caseSensitive,
      'matchWholeWords': entry.matchWholeWords,
      if (entry.worldview) 'extensions': <String, Object?>{'aster_worldview': true},
    };
  }
  return const JsonEncoder.withIndent('  ').convert(<String, Object?>{
    'name': info.name,
    'entries': entries,
  });
}

int _selectiveLogicOf(Object? value) {
  if (value is num) return value.toInt().clamp(0, 3);
  if (value is String) {
    final String text = value.trim().toLowerCase().replaceAll(RegExp(r'[\s-]+'), '_');
    // Accept ST constant names ('AND_ANY', 'NOT_ALL', 'NOT_ANY', 'AND_ALL') in
    // any case/separator spelling, plus numeric strings.
    if (text == 'and_all' || text == 'andall' || text == '3') return 3;
    if (text == 'not_any' || text == 'notany' || text == '2') return 2;
    if (text == 'not_all' || text == 'notall' || text == '1') return 1;
    if (text == 'and_any' || text == 'andany' || text == '0') return 0;
    final int? parsed = int.tryParse(text);
    if (parsed != null) return parsed.clamp(0, 3);
  }
  return 0;
}

int _firstInt(
  Map<String, Object?> raw,
  Map<String, Object?> ext,
  List<String> keys,
  int fallback,
) {
  for (final String key in keys) {
    if (raw[key] == null) continue;
    final int? v = _intOf(raw[key]);
    if (v != null) return v;
  }
  for (final String key in keys) {
    if (ext[key] == null) continue;
    final int? v = _intOf(ext[key]);
    if (v != null) return v;
  }
  return fallback;
}

String _roleOf(Object? value) {
  final String text = (value is String ? value : '').trim().toLowerCase();
  if (text == 'user' || text == 'assistant') return text;
  return 'system';
}

int _compareEntryKeys(String a, String b) {
  final int? left = int.tryParse(a);
  final int? right = int.tryParse(b);
  if (left != null && right != null) return left.compareTo(right);
  return a.compareTo(b);
}

bool _looksLikeEntryMap(Map<String, Object?> value) {
  if (value.isEmpty) return false;
  for (final MapEntry<String, Object?> entry in value.entries) {
    if (entry.value is! Map<String, Object?>) return false;
    if (int.tryParse(entry.key) == null) return false;
  }
  return true;
}

String _positionOf(Object? value) {
  if (value is String) {
    final String text = value.trim();
    if (_legacyByPosition.containsKey(text)) return text;
    final int? legacy = int.tryParse(text);
    if (legacy != null) return _positionByLegacy[legacy] ?? kLorePositionBeforeChar;
    return kLorePositionBeforeChar;
  }
  if (value is num) return _positionByLegacy[value.toInt()] ?? kLorePositionBeforeChar;
  return kLorePositionBeforeChar;
}

Object? _decodeJson(String text) {
  final String trimmed = text.trim();
  if (trimmed.isEmpty) return null;
  try {
    return jsonDecode(trimmed);
  } on FormatException {
    return _decodeLenient(trimmed);
  }
}

Object? _decodeLenient(String text) {
  try {
    return jsonDecode(text.replaceAll(RegExp(r',\s*([}\]])'), r'$1'));
  } on FormatException {
    return null;
  }
}

Map<String, Object?> _mapOf(Object? value) =>
    value is Map<String, Object?> ? value : const <String, Object?>{};

String? _stringOf(Object? value) {
  if (value is String) {
    final String trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
  return null;
}

int? _intOf(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim());
  return null;
}

bool? _boolOf(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    final String text = value.trim().toLowerCase();
    if (text == 'true' || text == '1') return true;
    if (text == 'false' || text == '0') return false;
  }
  return null;
}

List<String> _stringListOf(Object? value) {
  if (value is String) {
    final String trimmed = value.trim();
    return trimmed.isEmpty ? const <String>[] : <String>[trimmed];
  }
  if (value is List<Object?>) {
    return value
        .whereType<String>()
        .map((String s) => s.trim())
        .where((String s) => s.isNotEmpty)
        .toList();
  }
  return const <String>[];
}
