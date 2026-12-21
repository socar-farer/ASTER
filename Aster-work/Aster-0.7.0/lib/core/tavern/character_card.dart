/// SillyTavern character card (V1/V2/V3) model and parser.
///
/// Pure Dart: no Flutter imports, no extra dependencies. Real cards routinely
/// contain missing or mistyped fields, so every field is read defensively and a
/// card with only a name is still a valid card.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../domain/common.dart' show Json;
import 'png_chunks.dart';
import 'world_info.dart';

/// A parsed character card.
class CharacterCard {
  const CharacterCard({
    this.name = '',
    this.description = '',
    this.personality = '',
    this.scenario = '',
    this.firstMessage = '',
    this.messageExample = '',
    this.creatorNotes = '',
    this.systemPrompt = '',
    this.postHistoryInstructions = '',
    this.alternateGreetings = const <String>[],
    this.tags = const <String>[],
    this.creator,
    this.characterVersion,
    this.embeddedBook,
    this.extra = const <String, Object?>{},
    this.raw = const <String, Object?>{},
    this.createDate,
    this.specVersion = 1,
    this.nickname,
    this.talkativeness,
    this.fav = false,
    this.groupOnlyGreetings = const <String>[],
    this.worldBookName,
    this.aliases = const <String>[],
    this.depthPrompt,
  });

  final String name;
  final String description;
  final String personality;
  final String scenario;

  /// SillyTavern's `first_mes`.
  final String firstMessage;

  /// SillyTavern's `mes_example`.
  final String messageExample;

  /// SillyTavern's `creator_notes`.
  final String creatorNotes;

  /// SillyTavern's `system_prompt`.
  final String systemPrompt;

  /// SillyTavern's `post_history_instructions`.
  final String postHistoryInstructions;

  final List<String> alternateGreetings;
  final List<String> tags;
  final String? creator;
  final String? characterVersion;

  /// The `character_book` embedded in a V2/V3 card, if any.
  final TavernBook? embeddedBook;

  /// SillyTavern's `extensions` (or a bare card's `extra`).
  final Json extra;

  /// The untouched card object, so an export can round-trip fields this app
  /// does not model (unknown extensions, assets, spec-specific keys).
  final Json raw;

  /// Optional `create_date`. Null when the source card did not carry one; the
  /// app never invents a date.
  final String? createDate;

  /// 1 for a bare card, 2 for `chara_card_v2`, 3 for `chara_card_v3`.
  final int specVersion;

  /// SillyTavern `nickname` (display name overrides from `extensions` are read too).
  final String? nickname;

  /// SillyTavern `talkativeness`, 0..1. Maps to group-chat weighting/importance.
  final double? talkativeness;

  /// SillyTavern `fav` flag. A favourite card becomes a core cast member.
  final bool fav;

  /// `group_only_greetings`: openings that only appear in group conversations.
  final List<String> groupOnlyGreetings;

  /// `world` / `world_book` name the card was linked to in SillyTavern.
  final String? worldBookName;

  /// Alternate names from `aliases` / `nickname` / extensions.
  final List<String> aliases;

  /// SillyTavern `extensions.depth_prompt` map (`prompt`, `depth`, `role`).
  final Map<String, Object?>? depthPrompt;
}

/// A lorebook embedded in a character card.
class TavernBook {
  const TavernBook({this.name, this.entries = const <TavernLoreEntry>[]});

  final String? name;
  final List<TavernLoreEntry> entries;
}

/// Thrown by [parseCharacterCardPng] when the PNG has no usable card payload.
class TavernParseException implements Exception {
  const TavernParseException(this.message);

  final String message;

  @override
  String toString() => 'TavernParseException: $message';
}

/// Parses a card JSON document.
///
/// Accepts V2 (`spec: "chara_card_v2"` + `data`), V3 (`chara_card_v3`) and the
/// bare V1 shape where the card fields live at the top level. Returns null when
/// the text is not a JSON object or the object has no card fields at all;
/// individual malformed fields degrade to empty values with a warning.
CharacterCard? parseCharacterCardJson(String jsonText, {List<String>? warnings}) {
  final Object? decoded = _decodeJson(jsonText);
  if (decoded is! Map<String, Object?>) {
    warnings?.add('character card: JSON root is not an object');
    return null;
  }

  final String? spec = _stringOf(decoded['spec']);
  final bool wrapped =
      decoded['data'] is Map<String, Object?> && (spec != null || !_hasCardFields(decoded));
  final Map<String, Object?> source = wrapped ? _mapOf(decoded['data']) : decoded;
  if (spec != null && !wrapped) {
    warnings?.add('character card: spec "$spec" has no "data" object');
  }

  final List<String> alternateGreetings = _stringListOf(source['alternate_greetings']);
  final TavernBook? book = _bookOf(source['character_book'] ?? decoded['character_book'], warnings);
  final Map<String, Object?> extensions = _mapOf(source['extensions']);
  final String name = _stringOf(source['name']) ?? _stringOf(source['char_name']) ?? '';
  final String? nickname =
      _stringOf(source['nickname']) ?? _stringOf(extensions['nickname']);
  final List<String> aliases = _stringListOf(<String>[
    ..._stringListOf(source['aliases']),
    ..._stringListOf(extensions['aliases']),
    if (nickname != null && nickname != name) nickname,
  ]);
  final String description = _stringOf(source['description']) ?? '';
  final String personality = _stringOf(source['personality']) ?? '';
  final String scenario = _stringOf(source['scenario']) ?? '';
  final String firstMessage =
      _stringOf(source['first_mes'] ?? source['first_message'] ?? source['greeting']) ?? '';
  final String messageExample =
      _stringOf(source['mes_example'] ?? source['example_dialogue']) ?? '';

  final bool recognisable = wrapped ||
      spec != null ||
      name.isNotEmpty ||
      description.isNotEmpty ||
      personality.isNotEmpty ||
      scenario.isNotEmpty ||
      firstMessage.isNotEmpty ||
      messageExample.isNotEmpty ||
      alternateGreetings.isNotEmpty ||
      book != null;
  if (!recognisable) {
    warnings?.add('character card: object has no recognisable card fields');
    return null;
  }

  return CharacterCard(
    name: name,
    description: description,
    personality: personality,
    scenario: scenario,
    firstMessage: firstMessage,
    messageExample: messageExample,
    creatorNotes: _stringOf(source['creator_notes'] ?? source['creatorcomment']) ?? '',
    systemPrompt: _stringOf(source['system_prompt']) ?? '',
    postHistoryInstructions: _stringOf(source['post_history_instructions']) ?? '',
    alternateGreetings: alternateGreetings,
    tags: _stringListOf(source['tags']),
    creator: _stringOf(source['creator']),
    characterVersion: _stringOf(source['character_version']),
    embeddedBook: book,
    extra: _extraOf(source),
    raw: source,
    createDate: _stringOf(source['create_date']),
    specVersion: _specVersionOf(decoded, spec, wrapped: wrapped),
    nickname: nickname,
    talkativeness: _doubleOf(source['talkativeness'] ?? extensions['talkativeness'])
        ?.clamp(0.0, 1.0)
        .toDouble(),
    fav: _boolOf(source['fav'] ?? extensions['fav']),
    groupOnlyGreetings: _stringListOf(
      source['group_only_greetings'] ?? extensions['group_only_greetings'],
    ),
    worldBookName: _stringOf(source['world']) ??
        _stringOf(source['world_book']) ??
        _stringOf(extensions['world']) ??
        book?.name,
    aliases: aliases,
    depthPrompt: extensions['depth_prompt'] is Map
        ? _mapOf(extensions['depth_prompt'])
        : null,
  );
}

/// Reads a card out of a PNG's `chara` / `ccv3` text chunk.
///
/// Throws [TavernParseException] when the PNG carries no payload, the payload is
/// not decodable Base64/UTF-8, or it does not parse as a card.
CharacterCard parseCharacterCardPng(Uint8List bytes, {List<String>? warnings}) {
  final String? payload = extractCharaPayload(bytes, warnings: warnings);
  if (payload == null) {
    throw const TavernParseException('PNG has no usable chara/ccv3 payload');
  }
  final CharacterCard? card = parseCharacterCardJson(payload, warnings: warnings);
  if (card == null) {
    throw const TavernParseException('chara/ccv3 payload is not a character card');
  }
  return card;
}

/// Splits `mes_example` into individual example dialogues.
///
/// Splits on `<START>`, drops the leading `{{char}}:` / `{{user}}:` speaker
/// marker, ignores empty segments, keeps at most eight examples and truncates
/// each to 400 characters.
List<String> splitSpeechExamples(String mesExample) {
  final List<String> result = <String>[];
  for (final String segment in mesExample.split(RegExp(r'<START>', caseSensitive: false))) {
    String text = segment.trim();
    if (text.isEmpty) continue;
    text = text
        .replaceFirst(
          RegExp(r'^\{\{\s*(?:char|user)\s*\}\}\s*:\s*', caseSensitive: false),
          '',
        )
        .trim();
    if (text.isEmpty) continue;
    if (text.length > 400) text = text.substring(0, 400);
    result.add(text);
    if (result.length >= 8) break;
  }
  return result;
}

/// Maps SillyTavern's favourite/talkativeness hints onto the app's 1..5
/// importance scale. Neutral cards (no hints) stay at 3.
int cardImportance(CharacterCard card) {
  if (card.fav) return 5;
  final double? t = card.talkativeness;
  if (t == null) return 3;
  if (t < 0.2) return 2;
  if (t <= 0.6) return 3;
  if (t <= 0.85) return 4;
  return 5;
}

TavernBook? _bookOf(Object? raw, List<String>? warnings) {
  if (raw is! Map<String, Object?>) return null;
  return TavernBook(
    name: _stringOf(raw['name']),
    entries: parseLoreEntries(raw['entries'], warnings: warnings),
  );
}

Json _extraOf(Map<String, Object?> source) {
  final Map<String, Object?> extra = _mapOf(source['extra']);
  final Map<String, Object?> extensions = _mapOf(source['extensions']);
  if (extra.isEmpty) return extensions;
  if (extensions.isEmpty) return extra;
  return <String, Object?>{...extra, ...extensions};
}

int _specVersionOf(Map<String, Object?> root, String? spec, {required bool wrapped}) {
  if (spec != null) {
    if (spec.contains('v3')) return 3;
    if (spec.contains('v2')) return 2;
  }
  final String? declared = _stringOf(root['spec_version']);
  if (declared != null) {
    final int? major = int.tryParse(declared.split('.').first);
    if (major != null && major > 0) return major;
  }
  return wrapped ? 2 : 1;
}

bool _hasCardFields(Map<String, Object?> value) =>
    value.containsKey('name') ||
    value.containsKey('first_mes') ||
    value.containsKey('description') ||
    value.containsKey('personality') ||
    value.containsKey('mes_example');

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

List<String> _stringListOf(Object? value) {
  if (value is String) {
    final String trimmed = value.trim();
    return trimmed.isEmpty ? const <String>[] : <String>[trimmed];
  }
  if (value is List<Object?>) {
    final List<String> out = <String>[];
    for (final Object? item in value) {
      if (item is! String) continue;
      final String text = item.trim();
      if (text.isEmpty || out.contains(text)) continue;
      out.add(text);
    }
    return out;
  }
  return const <String>[];
}

double? _doubleOf(Object? value) {
  if (value is num) return value.toDouble();
  if (value is String) return double.tryParse(value.trim());
  return null;
}

bool _boolOf(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    final String v = value.trim().toLowerCase();
    return v == 'true' || v == '1' || v == 'yes';
  }
  return false;
}
