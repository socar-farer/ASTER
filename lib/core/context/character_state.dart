import '../domain/story_state.dart';
import '../domain/world.dart';

/// One place that maps a stable [Character] to its paths inside [StoryState].
///
/// Characters are anchored by id; names and aliases are only legacy/read
/// entry points. Writes prefer an existing valid legacy path so continuity is
/// preserved, otherwise they use the canonical `characters.<id>.<field>`.
class CharacterStateResolver {
  const CharacterStateResolver._();

  static String get root => 'characters';

  /// Candidate prefixes in resolution order: id, name, aliases.
  static List<String> candidatePrefixes(Character c) {
    final List<String> out = <String>[];
    void add(String raw) {
      final String key = raw.trim();
      if (key.isEmpty) return;
      final String path = normalizePath('$root.$key');
      if (validatePath(path) != null) return;
      if (out.contains(path)) return;
      out.add(path);
    }

    add(c.id);
    add(c.name);
    for (final String alias in c.aliases) {
      add(alias);
    }
    return out;
  }

  /// Existing prefix in state, or null when none of the candidates exist.
  static String? findPrefix(StoryState state, Character c) {
    for (final String prefix in candidatePrefixes(c)) {
      if (state.read(prefix) != null) return prefix;
    }
    return null;
  }

  /// Prefix used for reading: existing legacy path wins, else canonical id.
  static String readPrefix(StoryState state, Character c) =>
      findPrefix(state, c) ?? normalizePath('$root.${c.id}');

  static Object? read(StoryState state, Character c) => state.read(readPrefix(state, c));

  /// Canonical path for a field, always anchored on the stable id.
  static String canonicalPath(Character c, String field) =>
      normalizePath('$root.${c.id}.$field');

  /// Resolves a read/write path for [field] against [state].
  ///
  /// [preferExisting] is used by the status bar: if a legacy name/alias path
  /// already holds the field, editing it keeps the state tree continuous.
  static String resolveFieldPath(
    StoryState state,
    Character c,
    String field, {
    bool preferExisting = true,
  }) {
    final String cleanField = normalizePath(field);
    if (preferExisting) {
      for (final String prefix in candidatePrefixes(c)) {
        final String candidate = cleanField.isEmpty ? prefix : normalizePath('$prefix.$cleanField');
        if (state.read(candidate) != null) return candidate;
      }
    }
    return cleanField.isEmpty ? normalizePath('$root.${c.id}') : canonicalPath(c, cleanField);
  }

  /// Resolves a status-bar template (`characters.{characterId}.mood`) to the
  /// path that actually holds the value, preferring existing legacy paths.
  static String resolveTemplatePath(
    StoryState state,
    String template,
    Character? character,
  ) {
    final String normalized = normalizePath(template);
    if (character == null || !template.contains('{characterId}')) {
      return normalized;
    }
    for (final String key in <String>[character.id, character.name, ...character.aliases]) {
      final String candidate = normalizePath(template.replaceAll('{characterId}', key));
      if (validatePath(candidate) != null) continue;
      if (state.read(candidate) != null) return candidate;
    }
    return normalizePath(template.replaceAll('{characterId}', character.id));
  }

  /// Best-effort canonicalization of an arbitrary `characters.<key>.<rest>`
  /// path. Unknown keys are returned unchanged (open-world compatibility).
  static String canonicalizePath(
    StoryState state,
    String path,
    Iterable<Character> cast,
  ) {
    final String normalized = normalizePath(path);
    if (!normalized.startsWith('$root.')) return normalized;
    final List<String> parts = splitPath(normalized);
    if (parts.length < 3) return normalized;
    final String key = parts[1].toLowerCase();
    for (final Character c in cast) {
      final Iterable<String> names = <String>[c.id, c.name, ...c.aliases];
      if (!names.any((String n) => n.trim().toLowerCase() == key)) continue;
      final String rest = parts.sublist(2).join(kPathSeparator);
      return resolveFieldPath(state, c, rest);
    }
    return normalized;
  }

  /// Characters referenced by a `characters.<key>...` path, or null when the
  /// key does not match any cast member. Used by deterministic continuity
  /// checks to flag hallucinated actor paths.
  static Character? characterForPath(
    String path,
    Iterable<Character> cast,
  ) {
    final String normalized = normalizePath(path);
    if (!normalized.startsWith('$root.')) return null;
    final List<String> parts = splitPath(normalized);
    if (parts.length < 2) return null;
    final String key = parts[1].toLowerCase();
    for (final Character c in cast) {
      final Iterable<String> names = <String>[c.id, c.name, ...c.aliases];
      if (names.any((String n) => n.trim().toLowerCase() == key)) return c;
    }
    return null;
  }
}
