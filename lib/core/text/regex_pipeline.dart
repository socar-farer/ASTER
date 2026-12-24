/// Three-stage regex pipeline: model input, model output, display.
///
/// Requirements that shaped it:
///  * rules are individually enableable and testable,
///  * their effect is traceable (which rule fired, how many times),
///  * a broken pattern must never take down a generation, so failures are
///    reported per rule instead of thrown.
library;

import 'dart:convert';

enum RegexStage { input, output, display }

class RegexRule {
  const RegexRule({
    required this.id,
    required this.name,
    required this.pattern,
    required this.replacement,
    required this.stage,
    this.enabled = true,
    this.order = 0,
    this.caseSensitive = false,
    this.storyId,
    this.placement = '',
    this.promptOnly = false,
    this.displayOnly = false,
    this.minDepth,
    this.maxDepth,
    this.runOnEdit = false,
    this.substituteRegex = 0,
    this.sourceJson = const <String, Object?>{},
  });

  final String id;
  final String name;
  final String pattern;
  final String replacement;
  final RegexStage stage;
  final bool enabled;
  final int order;
  final bool caseSensitive;
  final String? storyId;
  final String placement;
  final bool promptOnly;
  final bool displayOnly;
  final int? minDepth;
  final int? maxDepth;
  final bool runOnEdit;

  /// SillyTavern substitute_regex mode (0 = none, 1 = raw, 2 = escaped).
  final int substituteRegex;
  final Map<String, Object?> sourceJson;

  /// Explicit placement, falling back to the legacy [stage] name when empty.
  String get effectivePlacement => placement.trim().isEmpty ? stage.name : placement;

  Map<String, Object?> toMap() => <String, Object?>{
        'id': id,
        'name': name,
        'pattern': pattern,
        'replacement': replacement,
        'stage': stage.name,
        'enabled': enabled ? 1 : 0,
        'order_no': order,
        'case_sensitive': caseSensitive ? 1 : 0,
        'story_id': storyId,
        'placement': placement,
        'prompt_only': promptOnly ? 1 : 0,
        'display_only': displayOnly ? 1 : 0,
        'min_depth': minDepth,
        'max_depth': maxDepth,
        'run_on_edit': runOnEdit ? 1 : 0,
        'substitute_regex': substituteRegex,
        'source_json': jsonEncode(sourceJson),
      };

  /// Row shape used by the persistence layer.
  Map<String, Object?> toRow() => toMap();

  static RegexRule fromRow(Map<String, Object?> row) => RegexRule(
        id: (row['id'] as String?) ?? '',
        name: (row['name'] as String?) ?? '',
        pattern: (row['pattern'] as String?) ?? '',
        replacement: (row['replacement'] as String?) ?? '',
        stage: RegexStage.values.firstWhere(
          (RegexStage s) => s.name == row['stage'],
          orElse: () => RegexStage.output,
        ),
        enabled: _intOf(row['enabled'], 1) != 0,
        order: _intOf(row['order_no'], 0),
        caseSensitive: _intOf(row['case_sensitive'], 0) != 0,
        storyId: row['story_id'] is String && (row['story_id']! as String).isNotEmpty
            ? row['story_id']! as String
            : null,
        placement: (row['placement'] as String?) ?? '',
        promptOnly: _intOf(row['prompt_only'], 0) != 0,
        displayOnly: _intOf(row['display_only'], 0) != 0,
        minDepth: row['min_depth'] == null ? null : _intOf(row['min_depth'], 0),
        maxDepth: row['max_depth'] == null ? null : _intOf(row['max_depth'], 0),
        runOnEdit: _intOf(row['run_on_edit'], 0) != 0,
        substituteRegex: _intOf(row['substitute_regex'], 0),
        sourceJson: _mapOf(row['source_json']),
      );

  static int _intOf(Object? v, int fallback) {
    if (v is bool) return v ? 1 : 0;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v) ?? fallback;
    return fallback;
  }

  static Map<String, Object?> _mapOf(Object? raw) {
    Object? v = raw;
    if (raw is String) {
      if (raw.trim().isEmpty) return const <String, Object?>{};
      try {
        v = jsonDecode(raw);
      } on FormatException {
        return const <String, Object?>{};
      }
    }
    if (v is Map) {
      return v.map((Object? k, Object? val) => MapEntry<String, Object?>('$k', val));
    }
    return const <String, Object?>{};
  }
}

class RegexHit {
  const RegexHit(this.ruleId, this.ruleName, this.count);

  final String ruleId;
  final String ruleName;
  final int count;
}

class RegexApplication {
  const RegexApplication(this.text, this.hits, this.failures);

  final String text;
  final List<RegexHit> hits;

  /// ruleId -> human readable reason (invalid pattern, etc.).
  final Map<String, String> failures;

  bool get changed => hits.isNotEmpty;

  Map<String, Object?> toTrace() => <String, Object?>{
        'hits': hits
            .map((RegexHit h) =>
                <String, Object?>{'id': h.ruleId, 'name': h.ruleName, 'count': h.count})
            .toList(),
        'failures': failures,
      };
}

class RegexPipeline {
  const RegexPipeline();

  /// Hard cap on how much text one rule may scan. A user rule running over a
  /// whole 50k-message export is never the intent, and bounding the input is
  /// the second line of defence against a pathological pattern.
  static const int maxInputChars = 200000;

  /// Cheap static heuristic for catastrophic-backtracking shapes: a quantified
  /// group whose body itself contains a quantifier (`(a+)+`, `(.*x)*`) or an
  /// alternation under a quantifier (`(a|ab)+`). Dart's RegExp has no execution
  /// timeout and runs on the calling isolate, so a rule like that would freeze
  /// the whole app; rejecting the shape up front is the only safe option
  /// without moving every regex into a worker isolate.
  ///
  /// Deliberately conservative: it may flag a harmless pattern, which the
  /// editor surfaces as a readable validation error the author can rework.
  static String? dangerousShape(String pattern) {
    // Strip escaped characters so `\(` or `\+` cannot fake a group/quantifier.
    final String stripped = pattern.replaceAll(RegExp(r'\\.'), '');
    final RegExp nestedQuantifier = RegExp(r'\([^()]*[+*][^()]*\)\s*[+*{]');
    if (nestedQuantifier.hasMatch(stripped)) {
      return '模式含量词嵌套（如 (a+)+），可能导致灾难性回溯，已拒绝执行';
    }
    final RegExp alternationQuantifier = RegExp(r'\([^()]*\|[^()]*\)\s*[+*{]');
    if (alternationQuantifier.hasMatch(stripped)) {
      return '模式含被量词修饰的分支（如 (a|ab)+），可能导致灾难性回溯，已拒绝执行';
    }
    return null;
  }

  /// Applies every enabled rule for [stage], in [RegexRule.order].
  ///
  /// [storyId] scopes story-specific rules; pass null for global-only.
  RegexApplication apply(List<RegexRule> rules, String text, RegexStage stage, {String? storyId}) {
    final List<RegexRule> active = rules
        .where((RegexRule r) =>
            r.enabled && r.stage == stage && (r.storyId == null || r.storyId == storyId))
        .toList()
      ..sort((RegexRule a, RegexRule b) => a.order.compareTo(b.order));

    String current = text;
    final List<RegexHit> hits = <RegexHit>[];
    final Map<String, String> failures = <String, String>{};

    for (final RegexRule rule in active) {
      try {
        final String? danger = dangerousShape(rule.pattern);
        if (danger != null) {
          failures[rule.id] = danger;
          continue;
        }
        if (current.length > maxInputChars) {
          failures[rule.id] = '文本超过 $maxInputChars 字符的规则处理上限，已跳过';
          continue;
        }
        final RegExp re = RegExp(rule.pattern, caseSensitive: rule.caseSensitive);
        int count = 0;
        current = current.replaceAllMapped(re, (Match m) {
          count += 1;
          return rule.replacement;
        });
        if (count > 0) {
          hits.add(RegexHit(rule.id, rule.name, count));
        }
      } on FormatException catch (e) {
        failures[rule.id] = e.message;
      }
    }
    return RegexApplication(current, hits, failures);
  }

  /// Validates a pattern without running it against content.
  String? validatePattern(String pattern) {
    try {
      RegExp(pattern);
    } on FormatException catch (e) {
      return e.message;
    }
    return dangerousShape(pattern);
  }
}
