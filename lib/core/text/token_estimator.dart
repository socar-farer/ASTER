/// Token estimation for budgeting.
///
/// No local BPE tokenizer can match every OpenAI-compatible provider, and the
/// brief explicitly says not to assume one. So this is a *deliberate estimate*:
///
/// - CJK ideographs / kana / hangul: ~1.5 tokens per character (cl100k-like).
/// - Latin text: ~1 token per 3.6 characters.
/// - Every message adds a fixed overhead for role/framing tokens.
///
/// Budget decisions use [estimate]; accounting prefers the provider's real
/// `usage` numbers and only falls back to this estimator when they are absent —
/// and marks the row as estimated so the UI can say so.
library;

class TokenEstimator {
  const TokenEstimator({
    this.charsPerLatinToken = 3.6,
    this.tokensPerCjkChar = 1.5,
    this.perMessageOverhead = 4,
    this.perNameOverhead = 2,
  });

  final double charsPerLatinToken;
  final double tokensPerCjkChar;
  final int perMessageOverhead;
  final int perNameOverhead;

  bool _isCjk(int rune) {
    return (rune >= 0x3040 && rune <= 0x30FF) || // kana
        (rune >= 0x3400 && rune <= 0x4DBF) || // ext A
        (rune >= 0x4E00 && rune <= 0x9FFF) || // unified
        (rune >= 0xF900 && rune <= 0xFAFF) || // compat
        (rune >= 0xAC00 && rune <= 0xD7AF) || // hangul
        (rune >= 0xFF00 && rune <= 0xFFEF); // fullwidth
  }

  int estimate(String? text) {
    if (text == null || text.isEmpty) return 0;
    int cjk = 0;
    int latin = 0;
    for (final int rune in text.runes) {
      if (_isCjk(rune)) {
        cjk += 1;
      } else {
        latin += 1;
      }
    }
    final double tokens =
        cjk * tokensPerCjkChar + (latin / charsPerLatinToken);
    return tokens.ceil();
  }

  int estimateMessage({required String role, required String content, String? name}) {
    return estimate(content) +
        perMessageOverhead +
        (name == null ? 0 : perNameOverhead) +
        estimate(role);
  }

  int estimateAll(Iterable<String> chunks) {
    int total = 0;
    for (final String c in chunks) {
      total += estimate(c);
    }
    return total;
  }

  /// Truncates [text] so that its estimate is at most [budget], keeping the end.
  ///
  /// Recent text is what matters in RP prose, so we cut from the front and mark
  /// the cut so the model (and the trace preview) can see it happened.
  String truncateTail(String text, int budget, {String marker = '[…truncated]\n'}) {
    if (budget <= 0) return '';
    if (estimate(text) <= budget) return text;
    final int markerCost = estimate(marker);
    final int available = budget - markerCost;
    if (available <= 0) return '';
    // One pass builds the per-rune costs and their suffix sums; the cut point
    // is then a single scan instead of re-estimating a rebuilt string per
    // binary-search step (which was O(n log n) with big constant factors).
    final List<int> runes = text.runes.toList(growable: false);
    final int n = runes.length;
    final List<double> suffix = List<double>.filled(n + 1, 0);
    for (int i = n - 1; i >= 0; i -= 1) {
      suffix[i] = suffix[i + 1] +
          (_isCjk(runes[i]) ? tokensPerCjkChar : 1 / charsPerLatinToken);
    }
    // Keep the longest suffix whose ceil-ed cost still fits the budget.
    int start = n;
    for (int i = 0; i < n; i += 1) {
      if (suffix[i].ceil() <= available) {
        start = i;
        break;
      }
    }
    return marker + String.fromCharCodes(runes.sublist(start));
  }
}
