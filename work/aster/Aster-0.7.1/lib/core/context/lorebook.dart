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

  /// Diagnostics only: probability misses, recursion rounds, unknown positions.
  /// Empty on a clean scan, so callers may treat it as "nothing to say".
  final List<String> notes;

  /// Entries that were considered but not injected, with a machine-readable
  /// reason (`disabled`, `keyword_miss`, `probability_miss`). Shown in the
  /// trace so "why didn't this lore trigger?" is answerable.
  final List<LoreSkip> skipped;

  List<LoreSkip> skippedWithReason(String reason) =>
      skipped.where((LoreSkip s) => s.reason == reason).toList(growable: false);

  bool get isEmpty => beforeChar.isEmpty &&
      afterChar.isEmpty &&
      beforeNote.isEmpty &&
      afterNote.isEmpty &&
      atDepth.isEmpty;

  int get count => beforeChar.length + afterChar.length + beforeNote.length + afterNote.length + atDepthEntries.length;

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
        'skipped': skipped
            .map((LoreSkip s) => <String, Object?>{'id': s.id, 'title': s.title, 'reason': s.reason})
            .toList(growable: false),
      };
}

/// One considered-but-not-injected lore entry with the reason it was skipped.
class LoreSkip {
  const LoreSkip({required this.id, required this.title, required this.reason});

  final String id;
  final String title;
  final String reason;
}

String loreSkipReasonLabel(String reason) => switch (reason) {
      'disabled' => '已禁用',
      'keyword_miss' => '未命中关键词',
      'probability_miss' => '概率未触发',
      _ => reason,
    };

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
/// - disabled entries never enter;
/// - [LoreEntry.constant] entries always enter (keywords and probability are
///   both ignored: that is what "always on" has to mean for a stable prefix);
/// - otherwise at least one of [LoreEntry.keys] must appear, and when
///   [LoreEntry.secondaryKeys] is non-empty one of those must appear too (AND);
/// - entries with no primary keys never match by keyword;
/// - [LoreEntry.probability] below 100 is rolled with [loreProbabilityRoll].
///
/// [maxDepth] bounds recursive scanning: selected entries with
/// [LoreEntry.recursive] contribute their text as extra scan input for at most
/// that many extra rounds, and an entry is never selected twice.
LoreScanResult scanLore({
  required List<LoreEntry> entries,
  required List<Message> recent,
  required String playerInput,
  int scanDepth = 4,
  int maxDepth = 3,
  int? seedSeq,
  String extraText = '',
}) {
  final List<LoreEntry> pool = entries.where((LoreEntry e) => e.enabled).toList()
    ..sort(_compareEntries);
  final List<LoreSkip> skipped = <LoreSkip>[
    for (final LoreEntry e in entries)
      if (!e.enabled) LoreSkip(id: e.id, title: e.title, reason: 'disabled'),
  ];
  final Set<String> missedReasons = <String>{};

  final String haystack = _buildHaystack(recent, playerInput, scanDepth, extraText);
  if (haystack.trim().isEmpty && !pool.any((LoreEntry e) => e.constant)) {
    for (final LoreEntry e in pool) {
      if (!e.constant) {
        skipped.add(LoreSkip(id: e.id, title: e.title, reason: 'keyword_miss'));
      }
    }
    return LoreScanResult(skipped: skipped);
  }

  final List<String> notes = <String>[];
  final List<LoreEntry> selected = <LoreEntry>[];
  final Set<String> selectedIds = <String>{};
  final StringBuffer recursiveSource = StringBuffer();

  String raw = haystack;
  String lowered = haystack.toLowerCase();
  final int rounds = maxDepth < 0 ? 0 : maxDepth;

  for (int round = 0; round <= rounds; round++) {
    final List<LoreEntry> added = <LoreEntry>[];
    for (final LoreEntry entry in pool) {
      if (selectedIds.contains(entry.id)) continue;
      final bool hit = entry.constant || _matchesKeys(entry, raw, lowered);
      if (!hit) continue;
      if (!entry.constant && !_rollHits(entry, seedSeq)) {
        notes.add('probability miss "${entry.title}" (${entry.probability}%)');
        missedReasons.add(entry.id);
        continue;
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
    notes.add('recursive round ${round + 1}: ${added.length} entr${added.length == 1 ? 'y' : 'ies'}');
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

  for (final LoreEntry e in pool) {
    if (selectedIds.contains(e.id)) continue;
    final String reason = missedReasons.contains(e.id) ? 'probability_miss' : 'keyword_miss';
    skipped.add(LoreSkip(id: e.id, title: e.title, reason: reason));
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

bool _matchesKeys(LoreEntry entry, String raw, String lowered) {
  final String hay = entry.caseSensitive ? raw : lowered;
  final List<String> primary = _normalizeKeys(entry.keys, entry.caseSensitive);
  if (primary.isEmpty) return false;
  if (!primary.any((String key) => _keyHit(hay, key, entry.matchWholeWords))) {
    return false;
  }
  if (!entry.selective) return true;
  final List<String> secondary = _normalizeKeys(entry.secondaryKeys, entry.caseSensitive);
  if (secondary.isEmpty) return true;
  final List<bool> hits = <bool>[
    for (final String key in secondary) _keyHit(hay, key, entry.matchWholeWords),
  ];
  switch (entry.selectiveLogic) {
    case 1: // NOT ALL
      return !hits.every((bool e) => e);
    case 2: // NOT ANY
      return !hits.any((bool e) => e);
    case 3: // AND ALL
      return hits.every((bool e) => e);
    default: // 0 = AND ANY
      return hits.any((bool e) => e);
  }
}

bool _keyHit(String haystack, String key, bool wholeWords) {
  if (key.isEmpty) return false;
  if (!wholeWords) return haystack.contains(key);
  // Latin keys match on word boundaries so "Ann" does not hit "Anniversary";
  // CJK has no word boundaries, so those keys keep substring matching.
  if (!RegExp(r'^[\x20-\x7E]+$').hasMatch(key)) return haystack.contains(key);
  return RegExp(
    '(?<![A-Za-z0-9])${RegExp.escape(key)}(?![A-Za-z0-9])',
  ).hasMatch(haystack);
}

List<String> _normalizeKeys(List<String> keys, bool caseSensitive) {
  final List<String> out = <String>[];
  for (final String key in keys) {
    final String k = caseSensitive ? key.trim() : key.trim().toLowerCase();
    if (k.isNotEmpty) out.add(k);
  }
  return out;
}

bool _rollHits(LoreEntry entry, int? seedSeq) {
  if (entry.probability >= 100) return true;
  if (entry.probability <= 0) return false;
  return loreProbabilityRoll(entry.id, seedSeq) < entry.probability;
}
