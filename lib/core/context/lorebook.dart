import '../domain/memory.dart';
import '../domain/message.dart';

/// Result of one lorebook scan, already bucketed by injection position.
///
/// The compiler does not decide *where* a keyword hit lands: the entry does, via
/// [LoreEntry.position]. This object is that decision, sorted and ready to be
/// spliced into the prompt.
class LoreScanResult {
  const LoreScanResult({
    this.beforeChar = const <LoreEntry>[],
    this.afterChar = const <LoreEntry>[],
    this.beforeNote = const <LoreEntry>[],
    this.afterNote = const <LoreEntry>[],
    this.atDepth = const <int, List<LoreEntry>>{},
    this.selected = const <LoreEntry>[],
    this.notes = const <String>[],
    this.skipped = const <LoreSkip>[],
    this.probabilityRolls = const <String, int>{},
  });

  /// Entries injected before the character/world definition.
  final List<LoreEntry> beforeChar;

  /// Entries injected after the character/world definition.
  final List<LoreEntry> afterChar;

  /// Entries injected immediately before the author's note.
  final List<LoreEntry> beforeNote;

  /// Entries injected immediately after the author's note.
  final List<LoreEntry> afterNote;

  /// Depth → entries inserted that many messages back from the end of the
  /// transcript. Keys are ascending.
  final Map<int, List<LoreEntry>> atDepth;

  /// Every selected entry in priority order (what got in, regardless of slot).
  final List<LoreEntry> selected;

  /// Diagnostics only: probability misses/bypasses, invalid regex warnings,
  /// recursion rounds, unknown positions. Empty on a clean scan.
  final List<String> notes;

  /// Entries that were considered but not injected, with a machine-readable
  /// reason (`disabled`, `keyword_miss`, `secondary_logic_miss`,
  /// `probability_miss`, `invalid_regex`). Shown in the trace so "why didn't
  /// this lore trigger?" is answerable.
  final List<LoreSkip> skipped;

  /// Entry id → deterministic roll (0..99) for non-constant entries that passed
  /// primary + selective matching and therefore participated in probability
  /// (including entries whose roll was bypassed). `constant` entries never roll.
  final Map<String, int> probabilityRolls;

  List<LoreSkip> skippedWithReason(String reason) =>
      skipped.where((LoreSkip s) => s.reason == reason).toList(growable: false);

  bool get isEmpty =>
      beforeChar.isEmpty &&
      afterChar.isEmpty &&
      beforeNote.isEmpty &&
      afterNote.isEmpty &&
      atDepth.isEmpty;

  int get count =>
      beforeChar.length +
      afterChar.length +
      beforeNote.length +
      afterNote.length +
      atDepthEntries.length;

  Iterable<LoreEntry> get atDepthEntries sync* {
    for (final List<LoreEntry> group in atDepth.values) {
      yield* group;
    }
  }

  /// Depths that actually received entries, ascending.
  List<int> get depths => atDepth.keys.toList()..sort();

  Map<String, Object?> toJson() => <String, Object?>{
        'beforeChar': beforeChar.map((LoreEntry e) => e.id).toList(),
        'afterChar': afterChar.map((LoreEntry e) => e.id).toList(),
        'beforeNote': beforeNote.map((LoreEntry e) => e.id).toList(),
        'afterNote': afterNote.map((LoreEntry e) => e.id).toList(),
        'atDepth': <String, Object?>{
          for (final MapEntry<int, List<LoreEntry>> e in atDepth.entries)
            '${e.key}': e.value.map((LoreEntry l) => l.id).toList(),
        },
        'notes': notes,
        'skipped': skipped.map((LoreSkip s) => s.toJson()).toList(growable: false),
        'probabilityRolls': probabilityRolls,
      };
}

/// One considered-but-not-injected lore entry with the reason it was skipped.
class LoreSkip {
  const LoreSkip({
    required this.id,
    required this.title,
    required this.reason,
    this.roll,
    this.probability,
    this.detail,
  });

  final String id;
  final String title;
  final String reason;

  /// This scan's 0..99 roll, populated on `probability_miss` skips.
  final int? roll;

  /// Probability threshold (0..100), populated on `probability_miss` skips.
  final int? probability;

  /// Human-readable extra detail (e.g. secondary logic failed, empty window).
  final String? detail;

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'title': title,
        'reason': reason,
        if (roll != null) 'roll': roll,
        if (probability != null) 'probability': probability,
        if (detail != null) 'detail': detail,
      };
}

String loreSkipReasonLabel(String reason) => switch (reason) {
      'disabled' => '已禁用',
      'keyword_miss' => '未命中关键词',
      'secondary_logic_miss' => '次级过滤条件未满足',
      'invalid_regex' => '正则关键字无效',
      'probability_miss' => '概率未触发',
      _ => reason,
    };

/// Maximum length (in UTF-16 code units) accepted for a regex trigger key.
const int kLoreMaxRegexKeyLength = 300;

/// Validates a trigger [key] when it is used as a regular expression (either
/// `useRegex` or `/pattern/` form). Plain-text keys return null.
///
/// Returns null when valid (or not a regex key), otherwise a short machine code:
/// `'too_long'`, `'dangerous'`, or `'syntax'`. Used by both [scanLore] and the UI.
String? loreRegexKeyError(String key, {bool useRegex = false}) {
  if (!isLoreRegexKey(key, useRegex: useRegex)) return null;
  final String trimmed = key.trim();
  final ({String pattern, bool ignoreCase})? delim = loreRegexDelimitedParts(trimmed);
  final String pattern = delim?.pattern ?? trimmed;
  if (pattern.isEmpty) return 'syntax';
  if (pattern.length > kLoreMaxRegexKeyLength || trimmed.length > kLoreMaxRegexKeyLength) {
    return 'too_long';
  }
  if (_isDangerousRegexShape(pattern)) return 'dangerous';
  try {
    RegExp(
      pattern,
      caseSensitive: !((delim?.ignoreCase ?? false)),
      multiLine: true,
    );
  } on FormatException {
    return 'syntax';
  }
  return null;
}

/// Lists the non-empty trimmed keys that will be treated as regex patterns.
List<String> loreRegexKeysIn(
  Iterable<String> keys, {
  bool useRegex = false,
}) {
  final List<String> out = <String>[];
  final Set<String> seen = <String>{};
  for (final String raw in keys) {
    final String k = raw.trim();
    if (k.isEmpty || !seen.add(k)) continue;
    if (isLoreRegexKey(k, useRegex: useRegex)) out.add(k);
  }
  return out;
}

/// Deterministic 0–99 roll for an entry under a given scan seed.
///
/// Deterministic on purpose: the same turn must compile to the same prompt when
/// re-run (previews, retries, and tests all depend on it), and a random roll
/// would make a "stable prefix" impossible to verify. Seeded by conversation
/// position, so the roll still varies from turn to turn.
int loreProbabilityRoll(String id, int? seedSeq) {
  const int offset = 0x811c9dc5;
  const int prime = 0x01000193;
  int hash = offset;
  for (final int unit in '${seedSeq ?? 0}|$id'.codeUnits) {
    hash = (hash ^ unit) * prime & 0xffffffff;
  }
  return hash % 100;
}

/// Scans [entries] against the recent conversation plus [playerInput].
///
/// Matching rules, in order:
/// - disabled entries never enter (`disabled`);
/// - [LoreEntry.constant] entries always enter (keywords and probability are
///   both ignored: that is what "always on" has to mean for a stable prefix);
/// - trigger keys (primary and secondary):
///   - treated as regex when `entry.useRegex == true` (each key is regex source,
///     or an optional `/pat/i` wrapper whose delimiters are stripped and `i`
///     forces case-insensitivity for that key) OR when an individual key is
///     literally `/pattern/` or `/pattern/flags` with flags in `gims`;
///   - regex keys run on the raw (un-lowercased) haystack via
///     `RegExp(pattern, caseSensitive: caseSensitive && !keyHasI, multiLine: true)`
///     and match directly by pattern — `matchWholeWords` is NOT wrapped around
///     regexes;
///   - invalid regex (syntax error, dangerous backtracking shape, or length
///     > [kLoreMaxRegexKeyLength]) never throws: that key does not match, a
///     one-time `'invalid regex key on "<title>"'` note is recorded, and if the
///     entry misses its primary keys with an invalid primary regex key, the skip
///     reason is `'invalid_regex'`;
///   - plain-text keys honour `caseSensitive` (lowercased Unicode match when
///     false) and `matchWholeWords` (ASCII word boundaries `(?<![A-Za-z0-9])...`
///     for Latin keys; CJK / non-ASCII keys fall back to substring contains);
/// - primary keys must have at least one hit (no primary keys = never keyword
///   matched); when `selective == true && secondaryKeys` is non-empty,
///   `selectiveLogic` follows SillyTavern `world_info.js` constants:
///   `AND_ANY = 0` (any secondary hits), `NOT_ALL = 1` (not all secondary hit),
///   `NOT_ANY = 2` (no secondary hits), `AND_ALL = 3` (all secondary hit).
///   If primary hit but selective logic rejects, skip reason is
///   `'secondary_logic_miss'` (distinct from `'keyword_miss'`);
/// - non-constant hits roll `loreProbabilityRoll(entry.id, seedSeq)` and pass
///   when `roll < probability` (so 0 always misses, 100 always passes), unless
///   `ignoreAllProbability` or `ignoreProbabilityIds` bypasses the roll (noted in
///   `notes` as `'probability bypassed for "<title>"'`). The roll value is still
///   recorded in [LoreScanResult.probabilityRolls] either way.
///
/// [maxDepth] bounds recursive scanning: selected entries with
/// [LoreEntry.recursive] contribute their text as extra scan input for at most
/// that many extra rounds, and an entry is never selected twice. Selective and
/// regex rules apply identically on every recursive round.
LoreScanResult scanLore({
  required List<LoreEntry> entries,
  required List<Message> recent,
  required String playerInput,
  int scanDepth = 4,
  int maxDepth = 3,
  int? seedSeq,
  String extraText = '',
  Set<String> ignoreProbabilityIds = const <String>{},
  bool ignoreAllProbability = false,
}) {
  final List<LoreEntry> pool = entries.where((LoreEntry e) => e.enabled).toList()
    ..sort(_compareEntries);
  final List<LoreSkip> skipped = <LoreSkip>[
    for (final LoreEntry e in entries)
      if (!e.enabled) LoreSkip(id: e.id, title: e.title, reason: 'disabled'),
  ];
  final List<String> notes = <String>[];
  final Set<String> emittedNotes = <String>{};
  void noteOnce(String message) {
    if (emittedNotes.add(message)) notes.add(message);
  }

  final String haystack = _buildHaystack(recent, playerInput, scanDepth, extraText);
  final List<LoreEntry> selected = <LoreEntry>[];
  final Set<String> selectedIds = <String>{};
  final StringBuffer recursiveSource = StringBuffer();
  final Map<String, int> probabilityRolls = <String, int>{};
  final Map<String, LoreSkip> probabilitySkips = <String, LoreSkip>{};
  final Map<String, ({bool hit, bool invalid})> keyHitCache =
      <String, ({bool hit, bool invalid})>{};
  final Set<String> invalidKeysReported = <String>{};

  void reportInvalid(LoreEntry entry, String rawKey) {
    final String id = '${entry.id} $rawKey';
    if (!invalidKeysReported.add(id)) return;
    noteOnce('invalid regex key on "${entry.title}"');
  }

  String raw = haystack;
  String lowered = haystack.toLowerCase();
  final int rounds = maxDepth < 0 ? 0 : maxDepth;

  for (int round = 0; round <= rounds; round++) {
    keyHitCache.clear();
    final List<LoreEntry> added = <LoreEntry>[];
    for (final LoreEntry entry in pool) {
      if (selectedIds.contains(entry.id)) continue;
      if (probabilitySkips.containsKey(entry.id)) continue;
      if (!entry.constant) {
        final _LoreMatchOutcome outcome = _evaluateEntry(
          entry,
          raw,
          lowered,
          keyHitCache,
          (String badKey) => reportInvalid(entry, badKey),
        );
        if (!outcome.primaryHit || !outcome.secondaryPass) continue;

        final int roll = loreProbabilityRoll(entry.id, seedSeq);
        probabilityRolls[entry.id] = roll;
        final bool bypass = ignoreAllProbability || ignoreProbabilityIds.contains(entry.id);
        if (bypass) {
          noteOnce('probability bypassed for "${entry.title}"');
        } else if (roll >= entry.probability) {
          // roll is in 0..99, so probability <= 0 always misses and >= 100 always
          // passes without special cases.
          notes.add('probability miss "${entry.title}" (${entry.probability}%)');
          probabilitySkips[entry.id] = LoreSkip(
            id: entry.id,
            title: entry.title,
            reason: 'probability_miss',
            roll: roll,
            probability: entry.probability,
            detail: '本次随机数 $roll ≥ 概率阈值 ${entry.probability}%',
          );
          continue;
        }
      }

      selected.add(entry);
      selectedIds.add(entry.id);
      added.add(entry);
      if (entry.recursive && entry.content.trim().isNotEmpty) {
        recursiveSource.write('\n${entry.content}');
      }
    }
    if (added.isEmpty) break;
    if (round == rounds) break;
    // Only recursive entries widen the scan text; without new text another
    // round would match nothing new, so stop instead of burning rounds.
    if (!added.any((LoreEntry e) => e.recursive && e.content.trim().isNotEmpty)) break;
    raw = '$haystack$recursiveSource';
    lowered = raw.toLowerCase();
    notes.add(
        'recursive round ${round + 1}: ${added.length} entr${added.length == 1 ? 'y' : 'ies'}');
  }

  final List<LoreEntry> beforeChar = <LoreEntry>[];
  final List<LoreEntry> afterChar = <LoreEntry>[];
  final List<LoreEntry> beforeNote = <LoreEntry>[];
  final List<LoreEntry> afterNote = <LoreEntry>[];
  final Map<int, List<LoreEntry>> atDepth = <int, List<LoreEntry>>{};

  for (final LoreEntry entry in selected) {
    switch (entry.position) {
      case kLorePosBeforeChar:
        beforeChar.add(entry);
      case kLorePosAfterChar:
        afterChar.add(entry);
      case kLorePosBeforeAuthorsNote:
        beforeNote.add(entry);
      case kLorePosAfterAuthorsNote:
        afterNote.add(entry);
      case kLorePosAtDepth:
        final int depth = entry.depth < 0 ? 0 : entry.depth;
        (atDepth[depth] ??= <LoreEntry>[]).add(entry);
      default:
        // Unknown position from an imported world file: keep the entry rather
        // than silently dropping lore the author wrote.
        notes.add('unknown position "${entry.position}" on "${entry.title}", using after_char');
        afterChar.add(entry);
    }
  }

  beforeChar.sort(_compareEntries);
  afterChar.sort(_compareEntries);
  beforeNote.sort(_compareEntries);
  afterNote.sort(_compareEntries);
  for (final List<LoreEntry> group in atDepth.values) {
    group.sort(_compareEntries);
  }
  final Map<int, List<LoreEntry>> sortedAtDepth = <int, List<LoreEntry>>{
    for (final int depth in atDepth.keys.toList()..sort()) depth: atDepth[depth]!,
  };

  // Haystack only grows across rounds, so evaluating unselected entries once
  // more against the final `raw` yields their exact last-round skip reason.
  for (final LoreEntry e in pool) {
    if (selectedIds.contains(e.id)) continue;
    final LoreSkip? probSkip = probabilitySkips[e.id];
    if (probSkip != null) {
      skipped.add(probSkip);
      continue;
    }
    final _LoreMatchOutcome outcome = _evaluateEntry(
      e,
      raw,
      lowered,
      keyHitCache,
      (String badKey) => reportInvalid(e, badKey),
    );
    if (!outcome.primaryHit) {
      if (outcome.invalidPrimary) {
        skipped.add(LoreSkip(
          id: e.id,
          title: e.title,
          reason: 'invalid_regex',
          detail: '主触发词含无效正则（语法错误、超长或危险回溯形状）',
        ));
      } else {
        skipped.add(LoreSkip(
          id: e.id,
          title: e.title,
          reason: 'keyword_miss',
          detail: raw.trim().isEmpty ? '扫描窗口内没有可匹配的文本' : '主触发词未在扫描窗口内命中',
        ));
      }
    } else {
      skipped.add(LoreSkip(
        id: e.id,
        title: e.title,
        reason: outcome.secondaryPass ? 'keyword_miss' : 'secondary_logic_miss',
        detail: outcome.invalidSecondary
            ? '次级关键字含无效正则，次级过滤未通过（selectiveLogic=${e.selectiveLogic}）'
            : '主触发词已命中，但未通过次级过滤逻辑（selectiveLogic=${e.selectiveLogic}）',
      ));
    }
  }

  return LoreScanResult(
    beforeChar: beforeChar,
    afterChar: afterChar,
    beforeNote: beforeNote,
    afterNote: afterNote,
    atDepth: sortedAtDepth,
    selected: selected,
    notes: notes,
    skipped: skipped,
    probabilityRolls: probabilityRolls,
  );
}

/// Priority first (higher = more important), then SillyTavern insertion order,
/// then title, then id: two entries showing the same text must never swap
/// places between turns.
int _compareEntries(LoreEntry a, LoreEntry b) {
  final int byPriority = b.priority.compareTo(a.priority);
  if (byPriority != 0) return byPriority;
  final int byOrder = a.insertionOrder.compareTo(b.insertionOrder);
  if (byOrder != 0) return byOrder;
  final int byTitle = a.title.compareTo(b.title);
  if (byTitle != 0) return byTitle;
  return a.id.compareTo(b.id);
}

String _buildHaystack(
  List<Message> recent,
  String playerInput,
  int scanDepth,
  String extraText,
) {
  final List<Message> usable = recent
      .where((Message m) => !m.deleted && m.includeInPrompt && m.content.trim().isNotEmpty)
      .toList();
  final int take = scanDepth < 0 ? 0 : scanDepth;
  final List<Message> window =
      usable.length <= take ? usable : usable.sublist(usable.length - take);
  return <String>[
    for (final Message m in window) m.content,
    if (playerInput.trim().isNotEmpty) playerInput,
    if (extraText.trim().isNotEmpty) extraText,
  ].join('\n');
}

class _LoreMatchOutcome {
  const _LoreMatchOutcome({
    required this.primaryHit,
    required this.secondaryPass,
    required this.invalidPrimary,
    required this.invalidSecondary,
  });

  final bool primaryHit;
  final bool secondaryPass;
  final bool invalidPrimary;
  final bool invalidSecondary;
}

_LoreMatchOutcome _evaluateEntry(
  LoreEntry entry,
  String raw,
  String lowered,
  Map<String, ({bool hit, bool invalid})> cache,
  void Function(String badKey) onInvalid,
) {
  final List<String> primary = _cleanKeys(entry.keys);
  bool primaryHit = false;
  bool invalidPrimary = false;
  for (final String key in primary) {
    final ({bool hit, bool invalid}) r = _cachedKeyMatch(
      key,
      entry,
      raw,
      lowered,
      cache,
    );
    if (r.invalid) {
      invalidPrimary = true;
      onInvalid(key);
    }
    if (r.hit) primaryHit = true;
  }
  if (!primaryHit) {
    return _LoreMatchOutcome(
      primaryHit: false,
      secondaryPass: false,
      invalidPrimary: invalidPrimary,
      invalidSecondary: false,
    );
  }
  if (!entry.selective) {
    return _LoreMatchOutcome(
      primaryHit: true,
      secondaryPass: true,
      invalidPrimary: invalidPrimary,
      invalidSecondary: false,
    );
  }
  final List<String> secondary = _cleanKeys(entry.secondaryKeys);
  if (secondary.isEmpty) {
    // Empty secondaryKeys never block a primary hit in any selectiveLogic mode
    // (including NOT_ALL / NOT_ANY whose vacuous truth would otherwise surprise).
    return _LoreMatchOutcome(
      primaryHit: true,
      secondaryPass: true,
      invalidPrimary: invalidPrimary,
      invalidSecondary: false,
    );
  }
  final List<bool> hits = <bool>[];
  bool invalidSecondary = false;
  for (final String key in secondary) {
    final ({bool hit, bool invalid}) r = _cachedKeyMatch(
      key,
      entry,
      raw,
      lowered,
      cache,
    );
    if (r.invalid) {
      invalidSecondary = true;
      onInvalid(key);
    }
    hits.add(r.hit);
  }
  // SillyTavern world_info.js constants (verified):
  //   AND_ANY = 0, NOT_ALL = 1, NOT_ANY = 2, AND_ALL = 3.
  final bool pass = switch (entry.selectiveLogic) {
    1 => !hits.every((bool e) => e), // NOT_ALL = 1
    2 => !hits.any((bool e) => e), // NOT_ANY = 2
    3 => hits.every((bool e) => e), // AND_ALL = 3
    _ => hits.any((bool e) => e), // AND_ANY = 0 (default)
  };
  return _LoreMatchOutcome(
    primaryHit: true,
    secondaryPass: pass,
    invalidPrimary: invalidPrimary,
    invalidSecondary: invalidSecondary,
  );
}

({bool hit, bool invalid}) _cachedKeyMatch(
  String key,
  LoreEntry entry,
  String raw,
  String lowered,
  Map<String, ({bool hit, bool invalid})> cache,
) {
  final String cacheKey = '${entry.useRegex ? 1 : 0}|${entry.caseSensitive ? 1 : 0}|'
      '${entry.matchWholeWords ? 1 : 0}|$key';
  final ({bool hit, bool invalid})? cached = cache[cacheKey];
  if (cached != null) return cached;
  final ({bool hit, bool invalid}) result = _keyMatch(key, raw, lowered, entry);
  cache[cacheKey] = result;
  return result;
}

({bool hit, bool invalid}) _keyMatch(
  String key,
  String raw,
  String lowered,
  LoreEntry entry,
) {
  final String? error = loreRegexKeyError(key, useRegex: entry.useRegex);
  if (error != null) return (hit: false, invalid: true);

  if (!isLoreRegexKey(key, useRegex: entry.useRegex)) {
    // Plain-text key.
    final String hay = entry.caseSensitive ? raw : lowered;
    final String needle = entry.caseSensitive ? key : key.toLowerCase();
    if (!entry.matchWholeWords) return (hit: hay.contains(needle), invalid: false);
    // Latin keys match on word boundaries so "Ann" does not hit "Anniversary";
    // CJK / non-ASCII keys have no word boundaries, so keep substring matching.
    if (!RegExp(r'^[\x20-\x7E]+$').hasMatch(needle)) {
      return (hit: hay.contains(needle), invalid: false);
    }
    final bool hit = RegExp(
      '(?<![A-Za-z0-9])${RegExp.escape(needle)}(?![A-Za-z0-9])',
    ).hasMatch(hay);
    return (hit: hit, invalid: false);
  }

  // Regex key: strip `/flags` wrapper when present; `i` flag in the wrapper
  // overrides case sensitivity to false for this key. Always match against raw.
  final ({String pattern, bool ignoreCase})? delim = loreRegexDelimitedParts(key);
  final String pattern = delim?.pattern ?? key;
  final bool caseSensitive = entry.caseSensitive && !(delim?.ignoreCase ?? false);
  final RegExp re = RegExp(pattern, caseSensitive: caseSensitive, multiLine: true);
  return (hit: re.hasMatch(raw), invalid: false);
}

List<String> _cleanKeys(List<String> keys) {
  final List<String> out = <String>[];
  for (final String key in keys) {
    final String k = key.trim();
    if (k.isNotEmpty) out.add(k);
  }
  return out;
}

/// Local lightweight mirror of `RegexPipeline.dangerousShape` (pure Dart, no
/// cross-module import needed): rejects nested quantifiers `(a+)+` and
/// quantified alternations `(a|ab)+` that can freeze the isolate.
bool _isDangerousRegexShape(String pattern) {
  final String stripped = pattern.replaceAll(RegExp(r'\\.'), '');
  if (RegExp(r'\([^()]*[+*][^()]*\)\s*[+*{]').hasMatch(stripped)) return true;
  if (RegExp(r'\([^()]*\|[^()]*\)\s*[+*{]').hasMatch(stripped)) return true;
  return false;
}
