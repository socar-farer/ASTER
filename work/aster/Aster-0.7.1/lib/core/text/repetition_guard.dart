/// Cross-reply repetition detector for roleplay prose.
///
/// The single most common complaint about model-written RP is that the same
/// turn of phrase ("嘴角勾起一抹弧度", "指尖微微一颤") keeps coming back every
/// few turns. A static banned-phrase list cannot catch this because the tic
/// differs per model and per story; what *can* be caught cheaply is a phrase
/// that literally recurred across the last few replies.
///
/// The guard scans a small window of recent assistant prose for character
/// shingles that appear in at least two *different* replies, and renders them
/// as a one-off avoidance note for the next prompt. It never edits text and
/// never blocks a turn: it only tells the model what to stop repeating.
library;

class RepetitionGuard {
  const RepetitionGuard({
    this.windowReplies = 3,
    this.shingleChars = 10,
    this.stride = 5,
    this.maxScanCharsPerReply = 1600,
    this.maxPhrases = 4,
    this.minPhraseChars = 8,
  });

  /// How many recent assistant replies are compared.
  final int windowReplies;

  /// Shingle length in characters; long enough to be a real phrase, short
  /// enough to survive small edits around it.
  final int shingleChars;

  /// Step between shingle starts; trades recall for speed.
  final int stride;

  /// Only the tail of each reply is scanned: tics live in the prose, and a
  /// 5000-character reply must not make this O(window × length²).
  final int maxScanCharsPerReply;

  /// Cap on how many phrases the note lists.
  final int maxPhrases;

  /// Shingles shorter than this (after trimming punctuation) are ignored.
  final int minPhraseChars;

  /// Returns the phrases that recur across at least two distinct replies.
  ///
  /// [replies] must be oldest-first; only the last [windowReplies] are used.
  List<String> repeatedPhrases(List<String> replies) {
    if (replies.length < 2) return const <String>[];
    final List<String> window = replies.length <= windowReplies
        ? replies
        : replies.sublist(replies.length - windowReplies);

    // shingle -> set of reply indices it occurred in.
    final Map<String, Set<int>> seen = <String, Set<int>>{};
    for (int r = 0; r < window.length; r += 1) {
      String text = window[r];
      if (text.length > maxScanCharsPerReply) {
        text = text.substring(text.length - maxScanCharsPerReply);
      }
      final Set<String> local = <String>{};
      for (int i = 0; i + shingleChars <= text.length; i += stride) {
        final String raw = text.substring(i, i + shingleChars);
        // Skip shingles that are mostly whitespace/punctuation: they repeat
        // trivially and carry no stylistic signal.
        final String core = raw.replaceAll(RegExp(r'[\s\p{P}]+', unicode: true), '');
        if (core.length < minPhraseChars) continue;
        local.add(raw);
      }
      for (final String shingle in local) {
        (seen[shingle] ??= <int>{}).add(r);
      }
    }

    final List<String> candidates = <String>[
      for (final MapEntry<String, Set<int>> e in seen.entries)
        if (e.value.length >= 2) e.key,
    ];
    if (candidates.isEmpty) return const <String>[];

    // Longer shingles first: they subsume the shorter overlapping ones.
    candidates.sort((String a, String b) => b.length.compareTo(a.length));
    final List<String> picked = <String>[];
    for (final String phrase in candidates) {
      // Drop a candidate that is already covered by a picked phrase (they
      // overlap heavily because of the stride).
      final bool covered = picked.any((String p) => p.contains(phrase) || phrase.contains(p));
      if (covered) continue;
      picked.add(phrase.trim());
      if (picked.length >= maxPhrases) break;
    }
    return picked;
  }

  /// The note injected into the next prompt, or null when nothing recurred.
  String? avoidanceNote(List<String> replies) {
    final List<String> phrases = repeatedPhrases(replies);
    if (phrases.isEmpty) return null;
    final String quoted = phrases.map((String p) => '「$p」').join('、');
    return '最近几段回复反复出现了这些措辞：$quoted。'
        '本回合请换用不同的表达方式与意象，避免逐字重复；保留事实，重写措辞。';
  }
}