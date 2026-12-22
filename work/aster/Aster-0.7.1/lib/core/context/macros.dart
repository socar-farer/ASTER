/// Prompt macro substitution for the context compiler.
///
/// Macros are the roleplay convention `{{char}}`, `{{user}}`, `{{world}}`,
/// `{{persona}}`, `{{time}}` and `{{date}}`. Substitution is a *single pass*:
/// replacement text is never rescanned, so a character literally named
/// `{{user}}` cannot smuggle a second macro through, and an unknown macro is
/// left exactly as written so the author can spot the typo in the preview
/// panel instead of silently sending an empty string to the model.
///
/// This library is pure Dart and has no Flutter dependency, like the rest of
/// `lib/core/context/`.
library;

/// `{{ name }}` with optional padding, ASCII identifier only.
///
/// Restricting the name to `[A-Za-z0-9_]` means literal braces in prose —
/// `{}` for an empty state map, `{{` in a code sample, JSON in the output
/// contract — are never mistaken for macros.
final RegExp _macroPattern = RegExp(r'\{\{\s*([A-Za-z0-9_]+)\s*\}\}');

/// The values a prompt author may interpolate.
///
/// A null (or empty) value means "not available this turn": the macro is left
/// verbatim rather than replaced with an empty string, so an unwired `{{time}}`
/// is visible instead of invisible.
class MacroContext {
  const MacroContext({
    this.char = '',
    this.user = '',
    this.world = '',
    this.persona = '',
    this.time,
    this.date,
    this.extra = const <String, String>{},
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

  /// Value for [key] (case-insensitive), or null when unknown/unavailable.
  String? resolve(String key) {
    final String lower = key.toLowerCase();
    switch (lower) {
      case 'char':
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
    }
    for (final MapEntry<String, String> entry in extra.entries) {
      if (entry.key.toLowerCase() == lower) return _nonEmpty(entry.value);
    }
    return null;
  }

  static String? _nonEmpty(String? value) =>
      value == null || value.trim().isEmpty ? null : value;
}

/// Replaces every known macro in [input]; unknown macros survive verbatim.
String applyMacros(String input, MacroContext ctx) {
  if (input.isEmpty || !input.contains('{{')) return input;
  return input.replaceAllMapped(_macroPattern, (Match match) {
    final String key = match.group(1)!;
    return ctx.resolve(key) ?? match.group(0)!;
  });
}

/// Null-tolerant convenience for optional block text.
String applyMacrosOrEmpty(String? input, MacroContext ctx) =>
    input == null || input.isEmpty ? '' : applyMacros(input, ctx);
