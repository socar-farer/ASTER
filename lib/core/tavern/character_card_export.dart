import 'dart:convert';
import 'dart:typed_data';

import '../domain/common.dart';
import '../domain/memory.dart';
import '../domain/story.dart';
import '../domain/world.dart';
import 'png_chunks.dart';

/// Builds a SillyTavern-compatible character card from the app's records.
///
/// Export defaults to the V2 shape (`spec: chara_card_v2` + `data`), which both
/// the bundled parser and the wider ecosystem read. Unknown fields captured at
/// import time are carried through under `data.extensions`, and app-only
/// information lives in the explicit `aster` namespace instead of polluting
/// standard keys.
class CharacterCardExport {
  const CharacterCardExport({
    required this.character,
    required this.world,
    this.settings,
    this.lore = const <LoreEntry>[],
    this.includeEmbeddedBook = true,
  });

  final Character character;
  final World world;
  final StorySettings? settings;
  final List<LoreEntry> lore;
  final bool includeEmbeddedBook;

  Json get _raw => character.extra['cardRaw'] is Map
      ? (character.extra['cardRaw']! as Map).map((Object? k, Object? v) => MapEntry(k.toString(), v))
      : <String, Object?>{};

  String _rawString(String key) {
    final Object? value = _raw[key];
    return value is String ? value.trim() : '';
  }

  String _extraString(String key) {
    final Object? value = character.extra[key];
    return value is String ? value.trim() : '';
  }

  List<String> _extraList(String key) {
    final Object? value = character.extra[key];
    if (value is! List) return const <String>[];
    return value
        .whereType<String>()
        .map((String e) => e.trim())
        .where((String e) => e.isNotEmpty)
        .toList(growable: false);
  }

  List<String> get _greetings {
    final List<String> list = settings?.greetings ?? const <String>[];
    if (list.isNotEmpty) return list;
    final Object? raw = character.extra['alternateGreetings'];
    final List<String> alternates = raw is List ? raw.whereType<String>().toList() : <String>[];
    final String first = _extraString('firstMessage');
    return <String>[if (first.isNotEmpty) first, ...alternates];
  }

  List<String> get _examples => character.speechExamples.isNotEmpty
      ? character.speechExamples
      : <String>[
          if (_extraString('messageExample').isNotEmpty) _extraString('messageExample'),
        ];

  List<String> get _tags {
    final Object? value = character.extra['tags'];
    if (value is List) return value.whereType<String>().toList(growable: false);
    final Object? rawTags = _raw['tags'];
    return rawTags is List ? rawTags.whereType<String>().toList(growable: false) : const <String>[];
  }

  Json buildData() {
    final List<String> greetings = _greetings;
    final List<String> examples = _examples;
    final Map<String, Object?> extensions = <String, Object?>{
      if (_raw['extensions'] is Map)
        ...(_raw['extensions']! as Map).map((Object? k, Object? v) => MapEntry(k.toString(), v)),
      if (character.extra['tavern'] is Map)
        ...(character.extra['tavern']! as Map).map((Object? k, Object? v) => MapEntry(k.toString(), v)),
      if (character.extra['depthPrompt'] is Map)
        'depth_prompt': character.extra['depthPrompt'],
      if (character.aliases.isNotEmpty) 'aliases': character.aliases,
      // Explicit namespace: everything the app knows but the card spec does not.
      'aster': <String, Object?>{
        'schema': 4,
        'worldId': world.id,
        'characterId': character.id,
        'role': character.role,
        'identityId': character.identityId,
        'themeColor': character.themeColor,
        'avatarPath': character.avatarPath,
        'speechStyle': character.speechStyle,
        'appearance': character.appearance,
        'background': character.background,
        'goals': character.goals,
        'forbidden': character.forbidden,
        'speechExamples': character.speechExamples,
        'importance': character.importance,
        'aliases': character.aliases,
        if (character.extra['aiIntake'] is Map) 'aiIntake': character.extra['aiIntake'],
      },
    };

    final Json data = <String, Object?>{
      ..._raw,
      'name': character.name,
      'description': character.persona.trim().isNotEmpty
          ? character.persona.trim()
          : (_extraString('cardDescription').isNotEmpty
              ? _extraString('cardDescription')
              : _rawString('description')),
      'personality': _extraString('cardPersonality').isNotEmpty
          ? _extraString('cardPersonality')
          : (_rawString('personality').isNotEmpty ? _rawString('personality') : character.speechStyle),
      'scenario': _extraString('scenario').isNotEmpty
          ? _extraString('scenario')
          : (_rawString('scenario').isNotEmpty ? _rawString('scenario') : world.setting),
      'first_mes': greetings.isNotEmpty ? greetings.first : _rawString('first_mes'),
      'mes_example': examples.isNotEmpty ? examples.join('\n<START>\n') : _rawString('mes_example'),
      'creator_notes': _extraString('creatorNotes').isNotEmpty
          ? _extraString('creatorNotes')
          : (_rawString('creator_notes').isNotEmpty ? _rawString('creator_notes') : character.background),
      'system_prompt': _extraString('systemPrompt').isNotEmpty
          ? _extraString('systemPrompt')
          : _rawString('system_prompt'),
      'post_history_instructions': _extraString('postHistoryInstructions').isNotEmpty
          ? _extraString('postHistoryInstructions')
          : _rawString('post_history_instructions'),
      'alternate_greetings': greetings.length > 1 ? greetings.sublist(1) : <String>[],
      if (_extraString('nickname').isNotEmpty || character.aliases.isNotEmpty)
        'nickname': _extraString('nickname').isNotEmpty
            ? _extraString('nickname')
            : character.aliases.first,
      if (_extraList('groupOnlyGreetings').isNotEmpty)
        'group_only_greetings': _extraList('groupOnlyGreetings'),
      if (_extraString('worldBookName').isNotEmpty) 'world': _extraString('worldBookName'),
      if (character.extra['talkativeness'] is num)
        'talkativeness': character.extra['talkativeness'],
      if (character.extra['fav'] is bool) 'fav': character.extra['fav'],
      'tags': _tags,
      'creator': _extraString('creator').isNotEmpty ? _extraString('creator') : _rawString('creator'),
      'character_version': _extraString('characterVersion').isNotEmpty
          ? _extraString('characterVersion')
          : _rawString('character_version'),
      'extensions': extensions,
      if (includeEmbeddedBook && lore.isNotEmpty) 'character_book': _book(),
      // Only emitted when the source card actually had one; a missing date is
      // never invented.
      if (_createDate() != null) 'create_date': _createDate(),
    };
    // Empty optional strings stay empty rather than being dropped: a reader can
    // tell "the author left it blank" from "the exporter lost it".
    return data;
  }

  String? _createDate() {
    final String fromExtra = _extraString('createDate');
    if (fromExtra.isNotEmpty) return fromExtra;
    final String fromRaw = _rawString('create_date');
    return fromRaw.isEmpty ? null : fromRaw;
  }

  static const Map<String, int> _legacyPosition = <String, int>{
    'before_char': 0,
    'after_char': 1,
    'before_authors_note': 2,
    'after_authors_note': 3,
    'at_depth': 4,
  };

  Json _book() => <String, Object?>{
        'name': _extraString('worldBookName').isNotEmpty
            ? _extraString('worldBookName')
            : world.title,
        'entries': <Object?>[
          for (final LoreEntry entry in lore)
            <String, Object?>{
              'keys': entry.keys,
              'secondary_keys': entry.secondaryKeys,
              'content': entry.content,
              'comment': entry.title,
              'name': entry.title,
              'enabled': entry.enabled,
              'constant': entry.constant,
              'selective': entry.selective,
              'selectiveLogic': entry.selectiveLogic,
              'insertion_order': entry.insertionOrder,
              'order': entry.insertionOrder,
              'priority': entry.priority,
              'probability': entry.probability,
              'useProbability': entry.probability < 100,
              'position': entry.position,
              'depth': entry.depth,
              'case_sensitive': entry.caseSensitive,
              'match_whole_words': entry.matchWholeWords,
              'exclude_recursion': !entry.recursive,
              'recursive': entry.recursive,
              'extensions': <String, Object?>{
                'position': _legacyPosition[entry.position] ?? 0,
                'probability': entry.probability,
                'useProbability': entry.probability < 100,
                'depth': entry.depth,
                'selectiveLogic': entry.selectiveLogic,
                'selective': entry.selective,
                'exclude_recursion': !entry.recursive,
                'case_sensitive': entry.caseSensitive,
                'match_whole_words': entry.matchWholeWords,
              },
            },
        ],
      };

  /// Full V3-shaped document. V2 is the default export; this is available for
  /// callers that explicitly need a V3 wrapper, and remains readable by the
  /// bundled parser.
  Json buildV3() {
    final Json data = buildData();
    data['spec'] = 'chara_card_v3';
    data['spec_version'] = '3.0';
    return <String, Object?>{'spec': 'chara_card_v3', 'spec_version': '3.0', 'data': data};
  }
  Json buildV2() => <String, Object?>{
        'spec': 'chara_card_v2',
        'spec_version': '2.0',
        'data': buildData(),
      };

  String toJson({bool v3 = false}) =>
      const JsonEncoder.withIndent('  ').convert(v3 ? buildV3() : buildV2());

  /// Embeds the card JSON into a copy of [avatarPng] as a `chara` text chunk,
  /// producing a `.png` character card that this app and SillyTavern can read.
  Uint8List toPng(Uint8List avatarPng, {bool v3 = false}) {
    final String payload = base64Encode(utf8.encode(toJson(v3: v3)));
    return embedPngTextChunks(avatarPng, <String, String>{
      v3 ? 'ccv3' : 'chara': payload,
    });
  }

  /// A human-readable field map for the card detail page.
  Map<String, String> previewFields() {
    final Json data = buildData();
    return <String, String>{
      'name': data['name']?.toString() ?? '',
      'description': data['description']?.toString() ?? '',
      'personality': data['personality']?.toString() ?? '',
      'scenario': data['scenario']?.toString() ?? '',
      'first_mes': data['first_mes']?.toString() ?? '',
      'alternate_greetings': (data['alternate_greetings'] as List<Object?>? ?? const <Object?>[])
          .map((Object? e) => e.toString())
          .join('\n---\n'),
      'mes_example': data['mes_example']?.toString() ?? '',
      'creator_notes': data['creator_notes']?.toString() ?? '',
      'system_prompt': data['system_prompt']?.toString() ?? '',
      'post_history_instructions': data['post_history_instructions']?.toString() ?? '',
      'tags': (data['tags'] as List<Object?>? ?? const <Object?>[]).join(', '),
      'creator': data['creator']?.toString() ?? '',
      'character_version': data['character_version']?.toString() ?? '',
      'create_date': data['create_date']?.toString() ?? '',
      'spec_version': data['spec_version']?.toString() ?? '',
      'nickname': data['nickname']?.toString() ?? '',
      'talkativeness': data['talkativeness']?.toString() ?? '',
      'fav': data['fav']?.toString() ?? '',
      'group_only_greetings':
          (data['group_only_greetings'] as List<Object?>? ?? const <Object?>[]).length.toString(),
      'character_book': (data['character_book'] as Map<String, Object?>?)?['entries'] is List
          ? '${((data['character_book']! as Map<String, Object?>)['entries']! as List<Object?>).length} 条'
          : '0 条',
    };
  }
}
