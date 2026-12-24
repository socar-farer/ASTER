/// Prompt macro engine for the context compiler (pure Dart, no Flutter imports).
///
/// ## Supported macros
///
/// Identity & context:
/// - `{{char}}`, `{{bot}}`, `<BOT>`, `<bot>` -> `ctx.char`.
/// - `{{user}}`, `<USER>`, `<user>` -> `ctx.user`.
/// - `{{charIfNotGroup}}` -> `ctx.char` when `!ctx.isGroup || ctx.explicitSpeaker`,
///   otherwise `ctx.groupFallback` (default `'助手'`).
/// - `{{world}}`, `{{persona}}`, `{{time}}`, `{{date}}`, `ctx.extra` keys (all
///   case-insensitive): replaced only when non-empty, otherwise kept verbatim
///   and NOT treated as unknown.
/// - `{{weekday}}` -> `ctx.weekday` if non-empty; otherwise derived from
///   `ctx.now` as English full weekday name (`Monday`..`Sunday`); if neither is
///   available it stays literal (known macro missing value, not unknown).
///
/// Random & dice:
/// - `{{random:a,b,c}}` / `{{pick:a,b,c}}` (equivalent): splits on commas outside
///   quotes; `\,` escapes a literal comma, `\\` escapes backslash, paired `"..."`
///   or `'...'` protect commas inside. Surrounding whitespace is trimmed and
///   empty options are dropped; if all options are empty it expands to `''`.
/// - `{{roll:1d20}}`, `{{roll:20}}`, `{{roll:d20}}`, `{{roll:2d6+3}}` (`d` or `D`,
///   `+K`/`-K`): `count` must be 1..100 (default 1), `sides` 1..10000, `bonus` is
///   clamped to -100000..100000. Invalid syntax or out-of-range `count`/`sides`
///   stays verbatim and is reported in `unknownMacros` with `name: 'roll(invalid)'`.
/// - Randomness is deterministic: with `ctx.state` it mixes `state.seed` with
///   `state.randomCallIndex++`; without `state` it mixes `ctx.seed ?? 0` with the
///   macro's character offset. Same seed + same call order => byte-identical.
///
/// Variables (names case-sensitive, values stored as strings, plain string
/// overwrite only — no `+` arithmetic in M3):
/// - `{{getvar::name}}` / `{{getvar:name}}` -> working variable value, or `''`
///   (empty string) when undefined. Plain `getvar` returns the raw stored string.
/// - `{{setvar::name::value}}` / `{{setvar:name:value}}` -> overwrites simulated
///   `variables[name]` (empty value overwrites too), appends a `MacroMutation`
///   with `persistent: true` to `state.mutations`, and expands to `''` in the
///   visible text (SillyTavern semantics: `setvar` emits no visible output).
/// - `{{settempvar::name::value}}` / single-colon form -> same, but mutation has
///   `persistent: false` (excluded from `persistentMutations` / `persistentUpdates`).
/// - Separator rule for setters: after the macro name, if the tail starts with
///   `::` the first `::` splits `name` and `value` (later `::` stay inside `value`);
///   otherwise the first `:` splits `name` and `value`. `name` is trimmed,
///   `value` keeps its text verbatim.
/// - Setter `value` pre-expands nested simple macros before writing: only
///   `{{getvar...}}`, simple identity/context macros and `ctx.extra` macros are
///   expanded, with recursion bounded to depth 5 (`depth > 5` returns the current
///   text unchanged). Nested `setvar`/`random`/`roll` are not executed in values.
/// - Without `ctx.state`, `getvar` reads `ctx.initialVariables` (plus this call's
///   own temporary writes) and setters write only a call-local map — external
///   state and `ctx.initialVariables` are never mutated.
///
/// Single-pass safety & unknown macros:
/// - Main text is scanned once, left to right. Replacement output is NEVER
///   rescanned as macros (so `char` = `'{{user}}'` cannot inject a second macro).
///   `<BOT>`/`<USER>` are handled even when the text contains no `{{`.
/// - Unknown macro rule: `{{...}}` whose name before `:` is a non-empty
///   `[A-Za-z0-9_]+` identifier that is neither a built-in nor in `ctx.extra`
///   stays literal and is recorded as `UnknownMacroOccurrence` with `name` equal
///   to that identifier (e.g. `'foo'` for `{{foo:bar}}`, `'getvar2'` for
///   `{{getvar2:x}}`) and `token` equal to the full literal (e.g. `'{{foo:bar}}'`).
/// - Non-identifier double braces such as `{{"a":1}}` (or prose with spaces/braces)
///   stay literal and are NOT reported as unknown. Single-brace JSON `{"a":1}`
///   never matches. Known macros lacking values (e.g. `{{time}}` with null time)
///   are never reported as unknown.
///
/// Persistence / preview model:
/// - `MacroRuntimeState` simulates one compile's variable environment. Preview
///   creates a fresh `MacroRuntimeState(initialVariables: base, ...)` each run so
///   repeated previews never accumulate mutations or dirty base variables.
/// - Only mutations actually committed by the caller (persistent ones via
///   `MacroSnapshot.persistentUpdates` / `persistentMutations`) should reach the
///   branch store; `settempvar` stays turn-local. `MacroContext.extra` keys are
///   checked case-insensitively after built-ins.
library;

import 'dart:convert';
import 'dart:math' as math;

/// Macro name identifier before any `:` separator.
final RegExp _identifierPattern = RegExp(r'^[A-Za-z0-9_]+$');

/// Inner non-nested `{{...}}` pattern used only for setter value expansion.
final RegExp _nestedMacroPattern = RegExp(r'\{\{([^{}]{1,600})\}\}');

/// Token start candidates scanned in a single left-to-right pass.
final RegExp _tokenStartPattern = RegExp(r'\{\{|<user>|<bot>', caseSensitive: false);

final RegExp _dicePattern = RegExp(r'^\s*(\d+)?[dD](\d+)\s*([+-]\s*\d+)?\s*$');
final RegExp _plainSidesPattern = RegExp(r'^\d+$');
final RegExp _whitespacePattern = RegExp(r'\s+');

const List<String> _weekdayNames = <String>[
  'Monday',
  'Tuesday',
  'Wednesday',
  'Thursday',
  'Friday',
  'Saturday',
  'Sunday',
];

const Set<String> _simpleMacroNames = <String>{
  'char',
  'bot',
  'user',
  'world',
  'persona',
  'time',
  'date',
  'weekday',
  'charifnotgroup',
};

const int _maxSetterInnerLength = 2000;
const int _maxNestedDepth = 5;

/// One simulated variable assignment produced by `{{setvar}}` or `{{settempvar}}`.
class MacroMutation {
  const MacroMutation({
    required this.name,
    required this.value,
    this.persistent = true,
  });

  factory MacroMutation.fromJson(Map<String, Object?> json) => MacroMutation(
        name: _asString(json['name']),
        value: _asString(json['value']),
        persistent: json['persistent'] is bool ? json['persistent'] as bool : true,
      );

  final String name;

  /// New string value (may be empty — empty string is a valid overwrite).
  final String value;

  /// `true` for `setvar`, `false` for `settempvar`.
  final bool persistent;

  Map<String, Object?> toJson() => <String, Object?>{
        'name': name,
        'value': value,
        'persistent': persistent,
      };

  @override
  bool operator ==(Object other) =>
      other is MacroMutation &&
      other.name == name &&
      other.value == value &&
      other.persistent == persistent;

  @override
  int get hashCode => Object.hash(name, value, persistent);

  @override
  String toString() => 'MacroMutation(name: $name, value: $value, persistent: $persistent)';
}

/// A macro-shaped token that could not be resolved and was left verbatim.
class UnknownMacroOccurrence {
  const UnknownMacroOccurrence({
    required this.token,
    required this.name,
    this.block = '',
  });

  factory UnknownMacroOccurrence.fromJson(Map<String, Object?> json) => UnknownMacroOccurrence(
        token: _asString(json['token']),
        name: _asString(json['name']),
        block: _asString(json['block']),
      );

  /// Full original literal, e.g. `{{foo:bar}}`.
  final String token;

  /// Identifier for display/dedup, e.g. `'foo'` (or `'roll(invalid)'`).
  final String name;

  /// Source block label passed by the caller, if any.
  final String block;

  Map<String, Object?> toJson() => <String, Object?>{
        'token': token,
        'name': name,
        'block': block,
      };

  @override
  bool operator ==(Object other) =>
      other is UnknownMacroOccurrence &&
      other.token == token &&
      other.name == name &&
      other.block == block;

  @override
  int get hashCode => Object.hash(token, name, block);

  @override
  String toString() => 'UnknownMacroOccurrence(token: $token, name: $name, block: $block)';
}

/// Output of [applyMacrosDetailed]: expanded text plus unknown macros found.
class MacroExpansionResult {
  const MacroExpansionResult({
    required this.text,
    this.unknownMacros = const <UnknownMacroOccurrence>[],
  });

  final String text;
  final List<UnknownMacroOccurrence> unknownMacros;
}

/// Immutable snapshot of a simulated macro run (for preview / replay / commit).
class MacroSnapshot {
  MacroSnapshot({
    this.seed = 0,
    DateTime? now,
    this.variables = const <String, String>{},
    this.baseVariables = const <String, String>{},
    this.variableMutations = const <MacroMutation>[],
    this.unknownMacros = const <UnknownMacroOccurrence>[],
    this.resolvedTexts = const <String, String>{},
  }) : now = now ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  factory MacroSnapshot.fromJson(Map<String, Object?> json) => MacroSnapshot(
        seed: _asInt(json['seed']),
        now: _parseDateTime(json['now']),
        variables: _jsonStringMap(json['variables']),
        baseVariables: _jsonStringMap(json['baseVariables']),
        variableMutations: _jsonMutations(json['variableMutations']),
        unknownMacros: _jsonUnknowns(json['unknownMacros']),
        resolvedTexts: _jsonStringMap(json['resolvedTexts']),
      );

  final int seed;
  final DateTime now;

  /// Final simulated variable environment after all setters ran.
  final Map<String, String> variables;

  /// Initial variable environment before simulation started.
  final Map<String, String> baseVariables;

  /// All simulated mutations, including `settempvar` (`persistent == false`).
  final List<MacroMutation> variableMutations;

  final List<UnknownMacroOccurrence> unknownMacros;
  final Map<String, String> resolvedTexts;

  /// Only persistent (`setvar`) mutations, in execution order.
  List<MacroMutation> get persistentMutations =>
      variableMutations.where((m) => m.persistent).toList(growable: false);

  /// Latest persistent value per variable name (last write wins).
  Map<String, String> get persistentUpdates {
    final Map<String, String> out = <String, String>{};
    for (final MacroMutation m in variableMutations) {
      if (m.persistent) out[m.name] = m.value;
    }
    return out;
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'seed': seed,
        'now': now.toIso8601String(),
        'variables': Map<String, String>.of(variables),
        'baseVariables': Map<String, String>.of(baseVariables),
        'variableMutations': variableMutations.map((m) => m.toJson()).toList(),
        'unknownMacros': unknownMacros.map((u) => u.toJson()).toList(),
        'resolvedTexts': Map<String, String>.of(resolvedTexts),
      };
}

/// Mutable per-compile simulation environment shared across blocks.
///
/// Create a fresh instance from the branch's persisted variable map for each
/// preview or compile so simulations never leak into each other or mutate the
/// persisted map. Commit persistent changes only when the turn commits.
class MacroRuntimeState {
  MacroRuntimeState({
    Map<String, Object?> initialVariables = const <String, Object?>{},
    this.seed = 0,
    DateTime? now,
    this.randomCallIndex = 0,
  })  : now = now ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        baseVariables = <String, String>{
          for (final MapEntry<String, Object?> e in initialVariables.entries)
            e.key: e.value?.toString() ?? '',
        },
        variables = <String, String>{
          for (final MapEntry<String, Object?> e in initialVariables.entries)
            e.key: e.value?.toString() ?? '',
        };

  /// Snapshot of stringified initial variables at construction time.
  final Map<String, String> baseVariables;

  /// Working variable map read by `getvar` and updated by setters.
  Map<String, String> variables;

  /// Every simulated mutation (both persistent and temporary).
  final List<MacroMutation> mutations = <MacroMutation>[];

  /// Unknown macros collected across expanded blocks.
  final List<UnknownMacroOccurrence> unknowns = <UnknownMacroOccurrence>[];

  /// Resolved block texts keyed by block label (accumulated per block).
  final Map<String, String> resolvedTexts = <String, String>{};

  int seed;
  DateTime now;

  /// Monotonic counter consumed by `random`/`pick`/`roll` for deterministic streams.
  int randomCallIndex;

  MacroSnapshot toSnapshot({Map<String, String>? resolvedTexts}) {
    final List<UnknownMacroOccurrence> deduped = <UnknownMacroOccurrence>[];
    final Set<UnknownMacroOccurrence> seen = <UnknownMacroOccurrence>{};
    for (final UnknownMacroOccurrence u in unknowns) {
      if (seen.add(u)) deduped.add(u);
    }
    return MacroSnapshot(
      seed: seed,
      now: now,
      variables: Map<String, String>.of(variables),
      baseVariables: Map<String, String>.of(baseVariables),
      variableMutations: List<MacroMutation>.of(mutations, growable: false),
      unknownMacros: List<UnknownMacroOccurrence>.unmodifiable(deduped),
      resolvedTexts: <String, String>{...this.resolvedTexts, ...?resolvedTexts},
    );
  }
}

/// The values a prompt author may interpolate.
///
/// For `char/user/world/persona/time/date/extra`, a null (or empty) value means
/// "not available this turn": the macro is left verbatim rather than replaced
/// with an empty string, so an unwired `{{time}}` is visible instead of invisible.
class MacroContext {
  const MacroContext({
    this.char = '',
    this.user = '',
    this.world = '',
    this.persona = '',
    this.time,
    this.date,
    this.extra = const <String, String>{},
    this.weekday,
    this.seed,
    this.now,
    this.state,
    this.isGroup = false,
    this.explicitSpeaker = false,
    this.groupFallback = '助手',
    this.initialVariables = const <String, Object?>{},
  });

  /// The active speaker, or the narrator when the turn has no speaker.
  final String char;

  /// The player persona's name.
  final String user;

  /// World title.
  final String world;

  /// Player persona description (falls back to the persona name).
  final String persona;

  /// Current clock time, e.g. `21:04`. Null keeps `{{time}}` literal.
  final String? time;

  /// Current date, e.g. `2026-11-24`. Null keeps `{{date}}` literal.
  final String? date;

  /// Author-defined macros. Looked up case-insensitively after the built-ins.
  final Map<String, String> extra;

  /// Explicit weekday label; when null and [now] is non-null, `{{weekday}}`
  /// derives English full name (`Monday`..`Sunday`) from [now].
  final String? weekday;

  /// Seed used when [state] is null (random/pick/roll deterministic seed).
  final int? seed;

  /// Fixed clock for macro simulation and weekday derivation.
  final DateTime? now;

  /// Shared simulation state for one compile. When null, variable writes only
  /// affect the current `applyMacros` / `applyMacrosDetailed` call.
  final MacroRuntimeState? state;

  final bool isGroup;
  final bool explicitSpeaker;
  final String groupFallback;

  /// Baseline variables read when [state] is null (never mutated).
  final Map<String, Object?> initialVariables;

  /// Value for [key] (case-insensitive), or null when unknown/unavailable.
  String? resolve(String key) {
    final String lower = key.toLowerCase();
    switch (lower) {
      case 'char':
      case 'bot':
        return _nonEmpty(char);
      case 'user':
        return _nonEmpty(user);
      case 'world':
        return _nonEmpty(world);
      case 'persona':
        return _nonEmpty(persona);
      case 'time':
        return _nonEmpty(time);
      case 'date':
        return _nonEmpty(date);
      case 'charifnotgroup':
        return isGroup && !explicitSpeaker ? _nonEmpty(groupFallback) : _nonEmpty(char);
      case 'weekday':
        final String? explicit = _nonEmpty(weekday);
        if (explicit != null) return explicit;
        final DateTime? clock = now;
        return clock == null ? null : _weekdayNames[clock.weekday - 1];
    }
    for (final MapEntry<String, String> entry in extra.entries) {
      if (entry.key.toLowerCase() == lower) return _nonEmpty(entry.value);
    }
    return null;
  }

  static String? _nonEmpty(String? value) => value == null || value.trim().isEmpty ? null : value;
}

/// Replaces every known macro in [input]; unknown macros survive verbatim.
///
/// Single pass over [input]: replacement text is never rescanned (only
/// `setvar`/`settempvar` values pre-expand nested simple variables internally).
String applyMacros(String input, MacroContext ctx) => applyMacrosDetailed(input, ctx).text;

/// Like [applyMacros], also returning unknown macro occurrences in [input].
MacroExpansionResult applyMacrosDetailed(
  String input,
  MacroContext ctx, {
  String block = '',
}) {
  if (input.isEmpty) {
    return const MacroExpansionResult(text: '');
  }
  final MacroRuntimeState? state = ctx.state;
  final Map<String, String> vars = state != null
      ? state.variables
      : <String, String>{
          for (final MapEntry<String, Object?> e in ctx.initialVariables.entries)
            e.key: e.value?.toString() ?? '',
        };
  final _MacroExpander expander = _MacroExpander(ctx: ctx, state: state, vars: vars, block: block);

  final StringBuffer out = StringBuffer();
  int cursor = 0;
  bool sawToken = false;
  for (final _MacroToken token in _scanTokens(input)) {
    sawToken = true;
    out.write(input.substring(cursor, token.start));
    out.write(expander.evaluate(token));
    cursor = token.end;
  }
  if (!sawToken) {
    return MacroExpansionResult(
      text: input,
      unknownMacros: expander.unknowns,
    );
  }
  out.write(input.substring(cursor));
  final String text = out.toString();
  if (state != null && block.isNotEmpty) {
    state.resolvedTexts[block] = text;
  }
  return MacroExpansionResult(
    text: text,
    unknownMacros: List<UnknownMacroOccurrence>.unmodifiable(expander.unknowns),
  );
}

/// Null-tolerant convenience for optional block text.
String applyMacrosOrEmpty(String? input, MacroContext ctx) =>
    input == null || input.isEmpty ? '' : applyMacros(input, ctx);

/// Pure scan returning unrecognized `{{...}}` macro-shaped tokens in [input].
///
/// Never executes macros and never reads/writes [MacroContext.state] or any
/// external state. Known macros lacking values (e.g. `{{time}}` without time)
/// and non-identifier `{{"a":1}}` literals are NOT reported.
List<UnknownMacroOccurrence> findUnknownMacros(
  String input, {
  String block = '',
  MacroContext? ctx,
}) {
  if (input.isEmpty || !input.contains('{{')) {
    return const <UnknownMacroOccurrence>[];
  }
  final _MacroExpander scanner = _MacroExpander(
    ctx: ctx ?? const MacroContext(),
    state: null,
    vars: const <String, String>{},
    block: block,
  );
  final List<UnknownMacroOccurrence> out = <UnknownMacroOccurrence>[];
  for (final _MacroToken token in _scanTokens(input)) {
    final UnknownMacroOccurrence? occ = scanner.unknownOccurrenceFor(token);
    if (occ != null) out.add(occ);
  }
  return out;
}

/// Stable non-negative 32-bit unsigned FNV-1a seed for a turn/branch/reroll.
int macroSeedFor(String storyId, String branchId, int targetSeq, {int reroll = 0}) {
  final String input = '$storyId|$branchId|$targetSeq|$reroll';
  int hash = 0x811c9dc5;
  for (final int byte in utf8.encode(input)) {
    hash ^= byte;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash;
}

// ---------------------------------------------------------------------------
// Internals
// ---------------------------------------------------------------------------

class _MacroToken {
  const _MacroToken({
    required this.start,
    required this.end,
    required this.literal,
    required this.inner,
    required this.isAngle,
  });

  final int start;
  final int end;
  final String literal;
  final String inner;
  final bool isAngle;
}

class _ParsedMacro {
  const _ParsedMacro({
    required this.name,
    required this.rawName,
    required this.hasColon,
    required this.argTail,
    required this.inner,
  });

  final String name;
  final String rawName;
  final bool hasColon;
  final String argTail;
  final String inner;
}

class _RollSpec {
  const _RollSpec(this.count, this.sides, this.bonus);

  final int count;
  final int sides;
  final int bonus;
}

class _MacroExpander {
  _MacroExpander({
    required this.ctx,
    required this.state,
    required this.vars,
    required this.block,
  }) : _extraLowerKeys = <String>{
          for (final String key in (ctx.extra.keys)) key.toLowerCase(),
        };

  final MacroContext ctx;
  final MacroRuntimeState? state;
  final Map<String, String> vars;
  final String block;
  final Set<String> _extraLowerKeys;
  final List<UnknownMacroOccurrence> unknowns = <UnknownMacroOccurrence>[];

  String evaluate(_MacroToken token) {
    if (token.isAngle) {
      if (token.literal.toLowerCase() == '<user>') {
        return ctx.resolve('user') ?? token.literal;
      }
      return ctx.resolve('bot') ?? token.literal;
    }

    final _ParsedMacro? parsed = _parseInner(token.inner);
    if (parsed == null) return token.literal;

    switch (parsed.name) {
      case 'random':
      case 'pick':
        return _evalRandom(parsed.argTail, token.start);
      case 'roll':
        final _RollSpec? roll = _parseRoll(parsed.hasColon ? parsed.argTail : '');
        if (roll == null) {
          final UnknownMacroOccurrence? occ = unknownOccurrenceFor(token);
          if (occ != null) _recordUnknown(occ);
          return token.literal;
        }
        return _evalRoll(roll, token.start);
      case 'getvar':
        final String key = parsed.hasColon ? parsed.argTail.trim() : '';
        return key.isEmpty ? '' : (vars[key] ?? '');
      case 'setvar':
      case 'settempvar':
        return _evalSetter(parsed, persistent: parsed.name == 'setvar');
    }

    if (!parsed.hasColon) {
      final String? resolved = ctx.resolve(parsed.name);
      if (resolved != null) return resolved;
    }

    final UnknownMacroOccurrence? occ = unknownOccurrenceFor(token);
    if (occ != null) {
      _recordUnknown(occ);
      return token.literal;
    }
    return token.literal;
  }

  /// Pure classification: does this token stay literal due to an unknown macro?
  UnknownMacroOccurrence? unknownOccurrenceFor(_MacroToken token) {
    if (token.isAngle) return null;
    final _ParsedMacro? parsed = _parseInner(token.inner);
    if (parsed == null) return null;

    switch (parsed.name) {
      case 'random':
      case 'pick':
      case 'getvar':
      case 'setvar':
      case 'settempvar':
        return null;
      case 'roll':
        final String spec = parsed.hasColon ? parsed.argTail : '';
        if (_parseRoll(spec) == null) {
          return UnknownMacroOccurrence(
            token: token.literal,
            name: 'roll(invalid)',
            block: block,
          );
        }
        return null;
    }

    if (_simpleMacroNames.contains(parsed.name) || _extraLowerKeys.contains(parsed.name)) {
      return null;
    }
    return UnknownMacroOccurrence(
      token: token.literal,
      name: parsed.rawName,
      block: block,
    );
  }

  void _recordUnknown(UnknownMacroOccurrence occ) {
    unknowns.add(occ);
    final MacroRuntimeState? s = state;
    if (s != null && !s.unknowns.contains(occ)) {
      s.unknowns.add(occ);
    }
  }

  int _nextSeed(int matchStart) {
    final MacroRuntimeState? s = state;
    if (s != null) {
      final int index = s.randomCallIndex++;
      return (s.seed ^ (index * 0x9e3779b9)) & 0xffffffff;
    }
    return ((ctx.seed ?? 0) ^ (matchStart * 0x9e3779b9)) & 0xffffffff;
  }

  String _evalRandom(String args, int matchStart) {
    final List<String> options = _splitOptions(args)
        .map((String o) => o.trim())
        .where((String o) => o.isNotEmpty)
        .toList(growable: false);
    if (options.isEmpty) return '';
    final math.Random rng = math.Random(_nextSeed(matchStart));
    return options[rng.nextInt(options.length)];
  }

  String _evalRoll(_RollSpec spec, int matchStart) {
    final math.Random rng = math.Random(_nextSeed(matchStart));
    int total = spec.bonus;
    for (int i = 0; i < spec.count; i++) {
      total += rng.nextInt(spec.sides) + 1;
    }
    return total.toString();
  }

  String _evalSetter(_ParsedMacro parsed, {required bool persistent}) {
    final int nameStart = parsed.inner.indexOf(parsed.rawName);
    final String tail = parsed.inner.substring(nameStart + parsed.rawName.length).trimLeft();
    String varName = '';
    String varValue = '';
    if (tail.startsWith('::')) {
      final String body = tail.substring(2);
      final int sep = body.indexOf('::');
      if (sep >= 0) {
        varName = body.substring(0, sep).trim();
        varValue = body.substring(sep + 2);
      } else {
        varName = body.trim();
      }
    } else if (tail.startsWith(':')) {
      final String body = tail.substring(1);
      final int sep = body.indexOf(':');
      if (sep >= 0) {
        varName = body.substring(0, sep).trim();
        varValue = body.substring(sep + 1);
      } else {
        varName = body.trim();
      }
    }

    if (varName.isNotEmpty) {
      final String expanded = _expandNestedValue(varValue, 0);
      vars[varName] = expanded;
      state?.mutations.add(
        MacroMutation(name: varName, value: expanded, persistent: persistent),
      );
    }
    // SillyTavern semantics: setvar/settempvar emit no visible text.
    return '';
  }

  /// Expands nested `getvar` and simple identity/extra macros up to depth 5.
  String _expandNestedValue(String text, int depth) {
    if (depth > _maxNestedDepth || !text.contains('{{')) return text;
    return text.replaceAllMapped(_nestedMacroPattern, (Match match) {
      final String literal = match.group(0)!;
      final _ParsedMacro? parsed = _parseInner(match.group(1)!);
      if (parsed == null) return literal;

      if (parsed.name == 'getvar') {
        final String key = parsed.hasColon ? parsed.argTail.trim() : '';
        final String raw = key.isEmpty ? '' : (vars[key] ?? '');
        return _expandNestedValue(raw, depth + 1);
      }
      if (!parsed.hasColon &&
          (_simpleMacroNames.contains(parsed.name) || _extraLowerKeys.contains(parsed.name))) {
        return ctx.resolve(parsed.name) ?? literal;
      }
      return literal;
    });
  }
}

/// Splits comma-separated options honoring `\,`, `\\` and `"..."`/`'...'`.
List<String> _splitOptions(String raw) {
  final List<String> out = <String>[];
  final StringBuffer buf = StringBuffer();
  String quote = '';
  for (int i = 0; i < raw.length; i++) {
    final String ch = raw[i];
    if (ch == '\\' && i + 1 < raw.length) {
      // `\,` -> literal comma, `\\` -> backslash; other `\x` unescapes to `x`.
      buf.write(raw[i + 1]);
      i++;
      continue;
    }
    if (quote.isNotEmpty) {
      if (ch == quote) {
        quote = '';
      } else {
        buf.write(ch);
      }
      continue;
    }
    if (ch == "'" || ch == '"') {
      quote = ch;
    } else if (ch == ',') {
      out.add(buf.toString());
      buf.clear();
    } else {
      buf.write(ch);
    }
  }
  out.add(buf.toString());
  return out;
}

_RollSpec? _parseRoll(String rawSpec) {
  final String spec = rawSpec.trim();
  if (spec.isEmpty || spec.length > 200) return null;

  int count;
  int sides;
  int bonus = 0;

  final RegExpMatch? dice = _dicePattern.firstMatch(spec);
  if (dice != null) {
    final String? countStr = dice.group(1);
    final int? parsedCount = countStr == null || countStr.isEmpty ? 1 : int.tryParse(countStr);
    final int? parsedSides = int.tryParse(dice.group(2)!);
    if (parsedCount == null || parsedSides == null) return null;
    count = parsedCount;
    sides = parsedSides;
    final String? bonusStr = dice.group(3);
    if (bonusStr != null) {
      final int? parsedBonus = int.tryParse(bonusStr.replaceAll(_whitespacePattern, ''));
      if (parsedBonus == null) return null;
      bonus = parsedBonus;
    }
  } else if (_plainSidesPattern.hasMatch(spec)) {
    final int? parsedSides = int.tryParse(spec);
    if (parsedSides == null) return null;
    count = 1;
    sides = parsedSides;
  } else {
    return null;
  }

  if (count < 1 || count > 100 || sides < 1 || sides > 10000) return null;
  bonus = bonus.clamp(-100000, 100000);
  return _RollSpec(count, sides, bonus);
}

_ParsedMacro? _parseInner(String rawInner) {
  final String inner = rawInner.trim();
  if (inner.isEmpty) return null;
  final int colonIdx = inner.indexOf(':');
  final String rawName = colonIdx >= 0 ? inner.substring(0, colonIdx).trim() : inner;
  if (!_identifierPattern.hasMatch(rawName)) return null;
  String argTail = '';
  if (colonIdx >= 0) {
    argTail = inner.substring(colonIdx + 1);
    if (argTail.startsWith(':')) argTail = argTail.substring(1);
  }
  return _ParsedMacro(
    name: rawName.toLowerCase(),
    rawName: rawName,
    hasColon: colonIdx >= 0,
    argTail: argTail,
    inner: inner,
  );
}

/// Scans non-overlapping tokens left to right, matching nested `{{...}}` inside
/// outer macro bodies (e.g. `{{setvar::b::prefix_{{getvar::a}}}}`) by brace depth.
Iterable<_MacroToken> _scanTokens(String input) sync* {
  int cursor = 0;
  while (cursor < input.length) {
    final Iterator<Match> matches = _tokenStartPattern.allMatches(input, cursor).iterator;
    if (!matches.moveNext()) break;
    final Match startMatch = matches.current;
    final String tag = startMatch.group(0)!;
    if (tag.startsWith('<')) {
      yield _MacroToken(
        start: startMatch.start,
        end: startMatch.end,
        literal: tag,
        inner: '',
        isAngle: true,
      );
      cursor = startMatch.end;
      continue;
    }

    int depth = 1;
    int scan = startMatch.end;
    int closeStart = -1;
    while (scan < input.length && depth > 0) {
      final int nextOpen = input.indexOf('{{', scan);
      final int nextClose = input.indexOf('}}', scan);
      if (nextClose < 0) break;
      if (nextOpen >= 0 && nextOpen < nextClose) {
        depth++;
        scan = nextOpen + 2;
      } else {
        depth--;
        if (depth == 0) {
          closeStart = nextClose;
          break;
        }
        scan = nextClose + 2;
      }
    }

    if (closeStart < 0) {
      // Unclosed `{{`: leave literal and continue scanning after it.
      cursor = startMatch.end;
      continue;
    }
    final int end = closeStart + 2;
    final String inner = input.substring(startMatch.end, closeStart);
    if (inner.isEmpty || inner.length > _maxSetterInnerLength) {
      cursor = end;
      continue;
    }
    yield _MacroToken(
      start: startMatch.start,
      end: end,
      literal: input.substring(startMatch.start, end),
      inner: inner,
      isAngle: false,
    );
    cursor = end;
  }
}

String _asString(Object? value) =>
    value is String ? value : (value == null ? '' : value.toString());

int _asInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse('$value') ?? 0;
}

DateTime _parseDateTime(Object? raw) {
  if (raw is String) {
    final DateTime? parsed = DateTime.tryParse(raw);
    if (parsed != null) return parsed;
  } else if (raw is int) {
    return DateTime.fromMillisecondsSinceEpoch(raw, isUtc: true);
  }
  return DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
}

Map<String, String> _jsonStringMap(Object? raw) {
  if (raw is! Map<Object?, Object?>) return <String, String>{};
  final Map<String, String> out = <String, String>{};
  raw.forEach((Object? key, Object? value) {
    if (key != null) out[key.toString()] = value?.toString() ?? '';
  });
  return out;
}

Map<String, Object?> _jsonObjectMap(Object? raw) {
  if (raw is! Map<Object?, Object?>) return <String, Object?>{};
  final Map<String, Object?> out = <String, Object?>{};
  raw.forEach((Object? key, Object? value) {
    if (key != null) out[key.toString()] = value;
  });
  return out;
}

List<MacroMutation> _jsonMutations(Object? raw) {
  if (raw is! List<Object?>) return <MacroMutation>[];
  final List<MacroMutation> out = <MacroMutation>[];
  for (final Object? item in raw) {
    if (item is Map<Object?, Object?>) {
      out.add(MacroMutation.fromJson(_jsonObjectMap(item)));
    }
  }
  return out;
}

List<UnknownMacroOccurrence> _jsonUnknowns(Object? raw) {
  if (raw is! List<Object?>) return <UnknownMacroOccurrence>[];
  final List<UnknownMacroOccurrence> out = <UnknownMacroOccurrence>[];
  for (final Object? item in raw) {
    if (item is Map<Object?, Object?>) {
      out.add(UnknownMacroOccurrence.fromJson(_jsonObjectMap(item)));
    }
  }
  return out;
}
