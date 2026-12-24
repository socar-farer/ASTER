/// Multi-stage regex pipeline (input, output, display, prompt, worldInfo).
///
/// Requirements that shaped it:
///  * rules are individually enableable and testable,
///  * their effect is traceable (which rule fired, how many times),
///  * a broken pattern must never take down a generation, so failures are
///    reported per rule instead of thrown,
///  * untrusted patterns can additionally run inside disposable worker isolates
///    with a hard wall-clock timeout ([RegexPipeline.applyIsolated]).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

/// Application stage of a rule.
///
/// [input], [output] and [display] keep their original indices (0, 1, 2) for
/// persisted data and legacy callers; [prompt] and [worldInfo] were appended.
enum RegexStage { input, output, display, prompt, worldInfo }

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

  /// Machine-readable placement: `userInput`, `prompt` (`aiOutputPrompt`),
  /// `display`, `worldInfo`, `slashCommand` or `reasoning`. Empty for legacy rules.
  final String placement;
  final bool promptOnly;
  final bool displayOnly;

  /// SillyTavern depth bounds (0 = newest message). Null = unbounded.
  final int? minDepth;
  final int? maxDepth;
  final bool runOnEdit;

  /// SillyTavern substitute_regex mode: 0 = none, 1 = raw macro substitution
  /// before compiling the pattern, 2 = substituted-then-matched (downgraded to 1
  /// by this engine; the stored value is preserved verbatim).
  final int substituteRegex;

  /// Original imported script JSON (or plugin metadata) for lossless round-trip.
  final Map<String, Object?> sourceJson;

  /// Explicit placement, falling back to the legacy [stage] name when empty.
  String get effectivePlacement => placement.trim().isEmpty ? stage.name : placement;

  /// Whether this rule is ever executed by the pipeline.
  ///
  /// Slash-command (`slashCommand`), reasoning (`reasoning`) and unknown
  /// (`saveOnly`) placements have no execution environment in this version:
  /// they are persisted only.
  bool get isExecutable {
    final String p = placement.trim();
    return p != 'slashCommand' && p != 'reasoning' && p != 'saveOnly';
  }

  /// Effective stage this rule executes at.
  ///
  /// Priority: non-executable placement keeps storage [stage] (never selected
  /// because [isExecutable] is false); `promptOnly` forces [RegexStage.prompt];
  /// `displayOnly` / `display` placement / `markdownOnly` (when not promptOnly)
  /// forces [RegexStage.display]; then explicit `placement` (`userInput`,
  /// `worldInfo`, `prompt`); finally legacy [stage] when [placement] is empty.
  RegexStage get executionStage {
    final String p = placement.trim();
    if (p == 'slashCommand' || p == 'reasoning') return stage;
    if (promptOnly || p == 'prompt' || p == 'aiOutputPrompt') {
      return RegexStage.prompt;
    }
    if (displayOnly || p == 'display' || (sourceJson['markdownOnly'] == true && !promptOnly)) {
      return RegexStage.display;
    }
    if (p == 'userInput') return RegexStage.input;
    if (p == 'worldInfo' || stage == RegexStage.worldInfo) return RegexStage.worldInfo;
    return stage;
  }

  /// Short machine label for UI and telemetry:
  /// `prompt`, `display`, `input`, `worldInfo` or `save_only`.
  String get executionTargetLabel {
    if (!isExecutable) return 'save_only';
    switch (executionStage) {
      case RegexStage.prompt:
      case RegexStage.output:
        return 'prompt';
      case RegexStage.display:
        return 'display';
      case RegexStage.input:
        return 'input';
      case RegexStage.worldInfo:
        return 'worldInfo';
    }
  }

  /// Whether this rule applies at message [depth] (0 = newest message).
  ///
  /// With `minDepth: 1, maxDepth: 3`, depth 0 is excluded and depths 1, 2, 3
  /// (2nd to 4th most recent messages) are included.
  bool appliesToDepth(int depth) {
    if (minDepth != null && depth < minDepth!) return false;
    if (maxDepth != null && depth > maxDepth!) return false;
    return true;
  }

  RegexRule copyWith({
    String? id,
    String? name,
    String? pattern,
    String? replacement,
    RegexStage? stage,
    bool? enabled,
    int? order,
    bool? caseSensitive,
    String? storyId,
    bool clearStoryId = false,
    String? placement,
    bool? promptOnly,
    bool? displayOnly,
    int? minDepth,
    bool clearMinDepth = false,
    int? maxDepth,
    bool clearMaxDepth = false,
    bool? runOnEdit,
    int? substituteRegex,
    Map<String, Object?>? sourceJson,
  }) {
    return RegexRule(
      id: id ?? this.id,
      name: name ?? this.name,
      pattern: pattern ?? this.pattern,
      replacement: replacement ?? this.replacement,
      stage: stage ?? this.stage,
      enabled: enabled ?? this.enabled,
      order: order ?? this.order,
      caseSensitive: caseSensitive ?? this.caseSensitive,
      storyId: clearStoryId ? null : (storyId ?? this.storyId),
      placement: placement ?? this.placement,
      promptOnly: promptOnly ?? this.promptOnly,
      displayOnly: displayOnly ?? this.displayOnly,
      minDepth: clearMinDepth ? null : (minDepth ?? this.minDepth),
      maxDepth: clearMaxDepth ? null : (maxDepth ?? this.maxDepth),
      runOnEdit: runOnEdit ?? this.runOnEdit,
      substituteRegex: substituteRegex ?? this.substituteRegex,
      sourceJson: sourceJson ?? this.sourceJson,
    );
  }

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

/// Result of interpreting `/pattern/flags` syntax.
///
/// Case-sensitivity contract: an explicit `i` flag always sets
/// [caseSensitive] to false. Without `i`, a `/.../` literal uses
/// `defaultCaseSensitive` (so callers pass `rule.caseSensitive`), and a plain
/// pattern (no delimiters) uses `defaultCaseSensitive` verbatim.
class ParsedRegexPattern {
  const ParsedRegexPattern({
    required this.pattern,
    this.caseSensitive = false,
    this.multiLine = false,
    this.dotAll = false,
    this.global = true,
    this.unknownFlags = const <String>[],
    this.hasDelimiters = false,
  });

  /// Regex source without surrounding `/` delimiters (`\/` unescaped to `/`).
  final String pattern;
  final bool caseSensitive;
  final bool multiLine;
  final bool dotAll;

  /// Always true: this pipeline performs global non-overlapping replacement.
  final bool global;

  /// Flags outside `g/i/m/s` (for example `u` or `y`); ignored at compile time.
  final List<String> unknownFlags;
  final bool hasDelimiters;
}

class RegexHit {
  const RegexHit(this.ruleId, this.ruleName, this.count, {this.order = 0});

  final String ruleId;
  final String ruleName;
  final int count;
  final int order;
}

class RegexApplication {
  const RegexApplication(
    this.text,
    this.hits,
    this.failures, {
    this.timingsMs = const <String, int>{},
    this.timedOutIds = const <String>[],
    this.invalidGroupIds = const <String>[],
  });

  final String text;
  final List<RegexHit> hits;

  /// ruleId -> human readable reason (invalid pattern, timeout, etc.).
  final Map<String, String> failures;

  /// ruleId -> elapsed milliseconds spent executing the rule.
  final Map<String, int> timingsMs;

  /// Rules aborted by the isolated worker timeout.
  final List<String> timedOutIds;

  /// Rules whose replacement referenced an out-of-range capture group.
  final List<String> invalidGroupIds;

  bool get changed => hits.isNotEmpty;

  Map<String, Object?> toTrace() => <String, Object?>{
        'hits': hits
            .map((RegexHit h) =>
                <String, Object?>{'id': h.ruleId, 'name': h.ruleName, 'count': h.count})
            .toList(),
        'failures': failures,
        'timedOutIds': timedOutIds,
        'invalidGroupIds': invalidGroupIds,
        'timingsMs': timingsMs,
      };
}

/// Top-level isolate entry point for [RegexPipeline.applyIsolated].
///
/// Must stay a top-level function (or static tear-off) because `Isolate.spawn`
/// cannot capture closures. All arguments arrive in a plain sendable map and
/// results go back through [SendPort] as a plain map.
void _regexWorkerMain(Map<String, Object?> message) {
  final SendPort replyTo = message['sendPort']! as SendPort;
  final Stopwatch sw = Stopwatch()..start();
  try {
    final RegExp re = RegExp(
      message['pattern']! as String,
      caseSensitive: message['caseSensitive']! as bool,
      multiLine: message['multiLine']! as bool,
      dotAll: message['dotAll']! as bool,
    );
    final String replacement = message['replacement']! as String;
    bool invalidGroup = false;
    int count = 0;
    final String out = (message['text']! as String).replaceAllMapped(re, (Match m) {
      count += 1;
      return RegexPipeline.expandReplacement(
        replacement,
        m,
        onInvalidGroup: () => invalidGroup = true,
      );
    });
    sw.stop();
    replyTo.send(<String, Object?>{
      'ok': true,
      'text': out,
      'count': count,
      'invalidGroup': invalidGroup,
      'elapsedMs': sw.elapsedMilliseconds,
    });
  } on FormatException catch (e) {
    replyTo.send(<String, Object?>{
      'ok': false,
      'error': e.message,
      'elapsedMs': sw.elapsedMilliseconds,
    });
  } on Object catch (e) {
    replyTo.send(<String, Object?>{
      'ok': false,
      'error': '$e',
      'elapsedMs': sw.elapsedMilliseconds,
    });
  }
}

class RegexPipeline {
  const RegexPipeline();

  /// Hard cap on how much text one rule may scan. A user rule running over a
  /// whole 50k-message export is never the intent, and bounding the input is
  /// the second line of defence against a pathological pattern.
  static const int maxInputChars = 200000;

  static const String invalidGroupWarning = '替换模板引用了不存在的捕获组，越界组已按空串展开';

  /// Cheap static heuristic for catastrophic-backtracking shapes: a quantified
  /// group whose body itself contains a quantifier (`(a+)+`, `(.*x)*`) or an
  /// alternation under a quantifier (`(a|ab)+`).
  ///
  /// Synchronous [apply] refuses these shapes up front. [applyIsolated] runs
  /// them inside a killable worker isolate so real timeouts prove the guard.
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

  /// Parses optional SillyTavern `/pattern/flags` delimiters.
  ///
  /// Supported flags: `g` (global, default), `i` (case-insensitive), `m`
  /// (multi-line `^`/`$`), `s` (dotAll). Unknown flags such as `u`/`y` are
  /// collected in [ParsedRegexPattern.unknownFlags] and otherwise ignored.
  static ParsedRegexPattern parsePattern(
    String rawPattern, {
    bool defaultCaseSensitive = false,
  }) {
    final String trimmed = rawPattern.trim();
    if (trimmed.length >= 2 && trimmed.startsWith('/')) {
      int closeSlash = -1;
      for (int i = trimmed.length - 1; i >= 1; i--) {
        if (trimmed[i] != '/') continue;
        int backslashes = 0;
        for (int j = i - 1; j >= 0 && trimmed[j] == '\\'; j--) {
          backslashes++;
        }
        if (backslashes.isEven) {
          closeSlash = i;
          break;
        }
      }
      if (closeSlash > 0) {
        final String flagPart = trimmed.substring(closeSlash + 1);
        if (RegExp(r'^[A-Za-z]*$').hasMatch(flagPart)) {
          final String rawBody = trimmed.substring(1, closeSlash);
          final StringBuffer body = StringBuffer();
          for (int i = 0; i < rawBody.length; i++) {
            final String ch = rawBody[i];
            if (ch == '\\' && i + 1 < rawBody.length && rawBody[i + 1] == '/') {
              body.write('/');
              i++;
            } else {
              body.write(ch);
            }
          }
          final List<String> unknown = <String>[];
          for (int i = 0; i < flagPart.length; i++) {
            final String f = flagPart[i];
            if (!'gims'.contains(f) && !unknown.contains(f)) {
              unknown.add(f);
            }
          }
          return ParsedRegexPattern(
            pattern: body.toString(),
            caseSensitive: flagPart.contains('i') ? false : defaultCaseSensitive,
            multiLine: flagPart.contains('m'),
            dotAll: flagPart.contains('s'),
            global: true,
            unknownFlags: unknown,
            hasDelimiters: true,
          );
        }
      }
    }
    return ParsedRegexPattern(
      pattern: rawPattern,
      caseSensitive: defaultCaseSensitive,
      global: true,
      hasDelimiters: false,
    );
  }

  /// Expands SillyTavern/JS-style replacement tokens without ever throwing.
  ///
  /// Supported tokens (documented & covered by tests):
  ///  * `\$` -> literal `$`, `\\` -> literal `\`; any other `\x` keeps `\x` verbatim;
  ///  * `$&` -> whole match (`group(0)`);
  ///  * `$1`..`$99` -> capture group `n` (`null` group -> `''`), JS fallback:
  ///    for two digits `$NN` where `NN > groupCount`, if `N` (first digit) is a
  ///    valid group, expands `$N` and leaves the second digit literal (so `$10`
  ///    with 1 group becomes `<group1>0`);
  ///  * an out-of-range group (including when `groupCount == 0`) expands to `''`
  ///    and invokes [onInvalidGroup] once per occurrence;
  ///  * `$0` is literal (`$0`), matching JS (`$&` is whole match).
  static String expandReplacement(
    String replacement,
    Match match, {
    void Function()? onInvalidGroup,
  }) {
    final StringBuffer out = StringBuffer();
    final int groupCount = match.groupCount;
    int i = 0;
    while (i < replacement.length) {
      final String ch = replacement[i];
      if (ch == r'\') {
        if (i + 1 >= replacement.length) {
          out.write(r'\');
          i++;
          continue;
        }
        final String next = replacement[i + 1];
        if (next == r'$') {
          out.write(r'$');
        } else if (next == r'\') {
          out.write(r'\');
        } else {
          out.write(r'\');
          out.write(next);
        }
        i += 2;
        continue;
      }
      if (ch == r'$') {
        if (i + 1 >= replacement.length) {
          out.write(r'$');
          i++;
          continue;
        }
        final String next = replacement[i + 1];
        if (next == '&') {
          out.write(match.group(0) ?? '');
          i += 2;
          continue;
        }
        if (_isAsciiDigit(next)) {
          final bool hasTwo = i + 2 < replacement.length && _isAsciiDigit(replacement[i + 2]);
          if (hasTwo) {
            final int two = int.parse(replacement.substring(i + 1, i + 3));
            final int one = int.parse(replacement[i + 1]);
            if (two >= 1 && two <= groupCount) {
              out.write(match.group(two) ?? '');
              i += 3;
              continue;
            }
            if (one >= 1 && one <= groupCount) {
              out.write(match.group(one) ?? '');
              i += 2; // second digit is emitted literally on the next iteration
              continue;
            }
            // Both two-digit and one-digit group numbers are out of range.
            onInvalidGroup?.call();
            i += 3;
            continue;
          }
          final int one = int.parse(next);
          if (one >= 1 && one <= groupCount) {
            out.write(match.group(one) ?? '');
          } else if (one >= 1) {
            onInvalidGroup?.call();
          } else {
            out.write(r'$0');
          }
          i += 2;
          continue;
        }
      }
      out.write(ch);
      i++;
    }
    return out.toString();
  }

  static bool _isAsciiDigit(String c) => c.codeUnitAt(0) >= 48 && c.codeUnitAt(0) <= 57;

  /// Applies every enabled rule for [stage], in stable [RegexRule.order] order.
  ///
  /// Synchronous safety: rules matching [dangerousShape] and inputs longer than
  /// [maxInputChars] are skipped with an entry in `failures` so UI callers never
  /// freeze. Use [applyIsolated] to run dangerous patterns under a real timeout.
  ///
  /// [storyId] scopes story-specific rules; pass null for global-only.
  /// [depth] when non-null filters rules through [RegexRule.appliesToDepth].
  RegexApplication apply(
    List<RegexRule> rules,
    String text,
    RegexStage stage, {
    String? storyId,
    int? depth,
    Map<String, String> macroValues = const <String, String>{},
  }) {
    final List<RegexRule> active = _selectRules(
      rules,
      stage,
      storyId: storyId,
      depth: depth,
    );

    String current = text;
    final List<RegexHit> hits = <RegexHit>[];
    final Map<String, String> failures = <String, String>{};
    final Map<String, int> timingsMs = <String, int>{};
    final List<String> invalidGroupIds = <String>[];

    for (final RegexRule rule in active) {
      final Stopwatch sw = Stopwatch()..start();
      try {
        final String patternSource = _effectivePatternBody(rule, macroValues);
        final String? danger = dangerousShape(patternSource);
        if (danger != null) {
          failures[rule.id] = danger;
          continue;
        }
        if (current.length > maxInputChars) {
          failures[rule.id] = '文本超过 $maxInputChars 字符的规则处理上限，已跳过';
          continue;
        }
        final RegExp re = _compileRule(rule, macroValues, body: patternSource);
        bool invalidGroup = false;
        int count = 0;
        current = current.replaceAllMapped(re, (Match m) {
          count += 1;
          return expandReplacement(
            rule.replacement,
            m,
            onInvalidGroup: () => invalidGroup = true,
          );
        });
        if (invalidGroup) {
          invalidGroupIds.add(rule.id);
          failures[rule.id] = invalidGroupWarning;
        }
        if (count > 0) {
          hits.add(RegexHit(rule.id, rule.name, count, order: rule.order));
        }
      } on FormatException catch (e) {
        failures[rule.id] = e.message;
      } finally {
        sw.stop();
        timingsMs[rule.id] = sw.elapsedMilliseconds;
      }
    }
    return RegexApplication(
      current,
      hits,
      failures,
      timingsMs: timingsMs,
      invalidGroupIds: invalidGroupIds,
    );
  }

  /// Runs active rules sequentially, each inside its own killable isolate.
  ///
  /// Unlike [apply], [dangerousShape] does NOT pre-filter rules here: a
  /// catastrophic pattern such as `(a+)+$` is executed inside its worker and
  /// killed by [timeoutMs] (`Isolate.immediate`), leaving text from prior rules
  /// intact and allowing later rules to keep running.
  Future<RegexApplication> applyIsolated(
    List<RegexRule> rules,
    String text,
    RegexStage stage, {
    String? storyId,
    int? depth,
    Map<String, String> macroValues = const <String, String>{},
    int timeoutMs = 150,
  }) async {
    final int budgetMs = timeoutMs <= 0 ? 1 : timeoutMs;
    final List<RegexRule> active = _selectRules(
      rules,
      stage,
      storyId: storyId,
      depth: depth,
    );

    String current = text;
    final List<RegexHit> hits = <RegexHit>[];
    final Map<String, String> failures = <String, String>{};
    final Map<String, int> timingsMs = <String, int>{};
    final List<String> timedOutIds = <String>[];
    final List<String> invalidGroupIds = <String>[];

    for (final RegexRule rule in active) {
      if (current.length > maxInputChars) {
        failures[rule.id] = '文本超过 $maxInputChars 字符的规则处理上限，已跳过';
        continue;
      }
      final ParsedRegexPattern parsed =
          parsePattern(rule.pattern, defaultCaseSensitive: rule.caseSensitive);
      final String body = _effectivePatternBody(rule, macroValues);

      final ReceivePort port = ReceivePort();
      final Completer<Map<String, Object?>> completer = Completer<Map<String, Object?>>();
      final StreamSubscription<Object?> sub = port.listen((Object? event) {
        if (!completer.isCompleted && event is Map) {
          completer
              .complete(event.map((Object? k, Object? v) => MapEntry<String, Object?>('$k', v)));
        }
      });
      Timer? timer;
      Isolate? isolate;
      final Stopwatch sw = Stopwatch()..start();
      try {
        timer = Timer(Duration(milliseconds: budgetMs), () {
          if (!completer.isCompleted) {
            completer.complete(<String, Object?>{'ok': false, 'timeout': true});
          }
        });
        isolate = await Isolate.spawn(
          _regexWorkerMain,
          <String, Object?>{
            'sendPort': port.sendPort,
            'pattern': body,
            'replacement': rule.replacement,
            'caseSensitive': parsed.caseSensitive,
            'multiLine': parsed.multiLine,
            'dotAll': parsed.dotAll,
            'text': current,
          },
        );
        final Map<String, Object?> result = await completer.future;
        sw.stop();
        timingsMs[rule.id] = (result['elapsedMs'] as int?) ?? sw.elapsedMilliseconds;
        if (result['timeout'] == true) {
          timedOutIds.add(rule.id);
          failures[rule.id] = '正则超时已拦截（超过 ${timeoutMs}ms）';
          timingsMs[rule.id] = budgetMs;
          continue;
        }
        if (result['ok'] != true) {
          failures[rule.id] = (result['error'] as String?) ?? '正则执行失败';
          continue;
        }
        current = (result['text'] as String?) ?? current;
        final int count = (result['count'] as int?) ?? 0;
        if (result['invalidGroup'] == true) {
          invalidGroupIds.add(rule.id);
          failures[rule.id] = invalidGroupWarning;
        }
        if (count > 0) {
          hits.add(RegexHit(rule.id, rule.name, count, order: rule.order));
        }
      } on Object catch (e) {
        if (!sw.isRunning) sw.start();
        sw.stop();
        timingsMs[rule.id] = sw.elapsedMilliseconds;
        failures[rule.id] = '$e';
      } finally {
        timer?.cancel();
        await sub.cancel();
        port.close();
        try {
          isolate?.kill(priority: Isolate.immediate);
        } on Object {
          // Isolate already exited on its own after replying.
        }
      }
    }

    return RegexApplication(
      current,
      hits,
      failures,
      timingsMs: timingsMs,
      timedOutIds: timedOutIds,
      invalidGroupIds: invalidGroupIds,
    );
  }

  static List<RegexRule> _selectRules(
    List<RegexRule> rules,
    RegexStage stage, {
    String? storyId,
    int? depth,
  }) {
    final List<(int, RegexRule)> indexed = <(int, RegexRule)>[
      for (int i = 0; i < rules.length; i++)
        if (_isSelected(rules[i], stage, storyId: storyId, depth: depth)) (i, rules[i]),
    ]..sort(((int, RegexRule) a, (int, RegexRule) b) {
        final int byOrder = a.$2.order.compareTo(b.$2.order);
        return byOrder != 0 ? byOrder : a.$1.compareTo(b.$1);
      });
    return <RegexRule>[for (final (int _, RegexRule r) in indexed) r];
  }

  static bool _isSelected(
    RegexRule r,
    RegexStage stage, {
    String? storyId,
    int? depth,
  }) {
    if (!r.enabled || !r.isExecutable) return false;
    if (r.storyId != null && r.storyId != storyId) return false;
    if (depth != null && !r.appliesToDepth(depth)) return false;

    final bool isLegacy = r.placement.trim().isEmpty && !r.promptOnly && !r.displayOnly;
    if (isLegacy) {
      // Legacy rules bind to r.stage. When a caller asks for `prompt`, also
      // allow rules explicitly marked with RegexStage.prompt.
      if (stage == RegexStage.prompt) {
        return r.stage == RegexStage.prompt;
      }
      return r.stage == stage;
    }
    if (stage == RegexStage.prompt && r.stage == RegexStage.prompt) return true;
    return r.executionStage == stage;
  }

  static RegExp _compileRule(
    RegexRule rule,
    Map<String, String> macroValues, {
    String? body,
  }) {
    final String source = body ?? _effectivePatternBody(rule, macroValues);
    final ParsedRegexPattern parsed =
        parsePattern(rule.pattern, defaultCaseSensitive: rule.caseSensitive);
    return RegExp(
      source,
      caseSensitive: parsed.caseSensitive,
      multiLine: parsed.multiLine,
      dotAll: parsed.dotAll,
    );
  }

  /// Pattern body after `/.../flags` stripping and optional macro substitution.
  ///
  /// For `substituteRegex` 1 (and 2 downgraded to 1), macros in [macroValues]
  /// (`{{char}}`, `{{user}}`, `{{world}}`, `{{persona}}`, case-insensitive keys)
  /// are substituted with RAW semantics: the value string is inserted verbatim
  /// into the regex source without `RegExp.escape` (matching SillyTavern mode 1).
  static String _effectivePatternBody(
    RegexRule rule,
    Map<String, String> macroValues,
  ) {
    String body = parsePattern(
      rule.pattern,
      defaultCaseSensitive: rule.caseSensitive,
    ).pattern;
    if ((rule.substituteRegex == 1 || rule.substituteRegex == 2) && macroValues.isNotEmpty) {
      for (final MapEntry<String, String> entry in macroValues.entries) {
        String key = entry.key.trim();
        if (key.startsWith('{{') && key.endsWith('}}')) {
          key = key.substring(2, key.length - 2).trim();
        }
        if (key.isEmpty) continue;
        final RegExp token = RegExp('{{\\s*${RegExp.escape(key)}\\s*}}', caseSensitive: false);
        // replaceAllMapped inserts the macro value verbatim (no `$` expansion).
        body = body.replaceAllMapped(token, (_) => entry.value);
      }
    }
    return body;
  }

  /// Validates a pattern without running it against content.
  String? validatePattern(String pattern) {
    final ParsedRegexPattern parsed = parsePattern(pattern);
    try {
      RegExp(
        parsed.pattern,
        multiLine: parsed.multiLine,
        dotAll: parsed.dotAll,
      );
    } on FormatException catch (e) {
      return e.message;
    }
    return dangerousShape(parsed.pattern);
  }
}
