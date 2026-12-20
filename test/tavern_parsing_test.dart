// Pure-logic tests for the tavern asset parsers: PNG chunks, character cards,
// world info and presets. Test PNGs are assembled byte by byte so the suite
// depends on no external files.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:aster_rp/core/tavern/character_card.dart';
import 'package:aster_rp/core/tavern/png_chunks.dart';
import 'package:aster_rp/core/tavern/preset.dart';
import 'package:aster_rp/core/tavern/world_info.dart';

/// Big-endian uint32, the PNG length/CRC encoding.
List<int> _u32(int value) => <int>[
      (value >> 24) & 0xFF,
      (value >> 16) & 0xFF,
      (value >> 8) & 0xFF,
      value & 0xFF,
    ];

List<int> _chunk(String type, List<int> data, {bool validCrc = true}) {
  final List<int> body = <int>[...latin1.encode(type), ...data];
  return <int>[..._u32(data.length), ...body, ..._u32(validCrc ? pngCrc32(body) : 0)];
}

Uint8List _png(List<List<int>> chunks) {
  final List<int> bytes = <int>[137, 80, 78, 71, 13, 10, 26, 10];
  for (final List<int> chunk in chunks) {
    bytes.addAll(chunk);
  }
  return Uint8List.fromList(bytes);
}

List<int> _ihdr() => _chunk('IHDR', List<int>.filled(13, 0));

List<int> _text(String keyword, String text) =>
    _chunk('tEXt', <int>[...latin1.encode(keyword), 0, ...latin1.encode(text)]);

List<int> _itxt(String keyword, String text) => _chunk('iTXt', <int>[
      ...latin1.encode(keyword),
      0,
      0, // compression flag: uncompressed
      0, // compression method
      ...latin1.encode('en'),
      0,
      0, // empty translated keyword + NUL
      ...utf8.encode(text),
    ]);

List<int> _end() => _chunk('IEND', const <int>[]);

String _v2CardJson() => jsonEncode(<String, Object?>{
      'spec': 'chara_card_v2',
      'spec_version': '2.0',
      'data': <String, Object?>{
        'name': '莉亚',
        'description': '一位流浪的剑士。',
        'personality': '冷静，偶尔毒舌',
        'scenario': '雨夜的旅店',
        'first_mes': '你来了。',
        'mes_example': '<START>\n{{char}}: 别站在门口。\n{{user}}: 好。<START>{{char}}: 坐吧。',
        'creator_notes': '测试卡',
        'system_prompt': '保持角色',
        'post_history_instructions': '不要出戏',
        'alternate_greetings': <String>['晚上好。', '又是你。'],
        'tags': <String>['fantasy', 'sword'],
        'creator': 'tester',
        'character_version': '1.2',
        'extensions': <String, Object?>{
          'depth_prompt': <String, Object?>{'depth': 4},
        },
        'character_book': <String, Object?>{
          'name': '旅店设定',
          'entries': <Object?>[
            <String, Object?>{
              'keys': <String>['旅店'],
              'content': '旅店有两层。',
              'enabled': true,
            },
          ],
        },
      },
    });

String _bareCardJson() => jsonEncode(<String, Object?>{
      'name': 'Bare',
      'description': 'description',
      'personality': 'personality',
      'scenario': 'scenario',
      'first_mes': 'hello',
      'mes_example': '<START>{{user}}: hi',
      'creator_notes': 'notes',
      'system_prompt': 'sys',
      'post_history_instructions': 'post',
      'alternate_greetings': <String>['alt'],
      'tags': <String>['tag'],
      'creator': 'creator',
      'character_version': '0.1',
    });

void main() {
  group('png chunks', () {
    test('parsePngChunks reads a well-formed chunk stream', () {
      final Uint8List bytes = _png(<List<int>>[_ihdr(), _text('chara', 'abc'), _end()]);
      final List<PngChunk> chunks = parsePngChunks(bytes);
      expect(chunks.map((PngChunk c) => c.type).toList(), <String>['IHDR', 'tEXt', 'IEND']);
      expect(latin1.decode(chunks[1].data), startsWith('chara\u0000'));
    });

    test('parsePngChunks stops at IDAT while text scanning continues', () {
      final Uint8List bytes = _png(<List<int>>[
        _ihdr(),
        _chunk('IDAT', <int>[1, 2, 3]),
        _text('ccv3', 'late'),
        _end(),
      ]);
      expect(parsePngChunks(bytes).map((PngChunk c) => c.type).toList(), <String>['IHDR', 'IDAT']);
      expect(readPngTextChunks(bytes).single.keyword, 'ccv3');
    });

    test('parsePngChunks rejects a missing signature without throwing', () {
      final List<String> warnings = <String>[];
      final List<PngChunk> chunks = parsePngChunks(
        Uint8List.fromList(<int>[0, 1, 2, 3, 4, 5, 6, 7, 8]),
        warnings: warnings,
      );
      expect(chunks, isEmpty);
      expect(warnings.single, contains('signature'));
    });

    test('a bad CRC is reported but the chunk is kept', () {
      final List<String> warnings = <String>[];
      final Uint8List bytes = _png(<List<int>>[
        _ihdr(),
        _chunk('tEXt', <int>[...latin1.encode('chara'), 0, ...latin1.encode('x')], validCrc: false),
        _end(),
      ]);
      final List<PngChunk> chunks = parsePngChunks(bytes, warnings: warnings);
      expect(chunks.length, 3);
      expect(warnings.single, contains('CRC'));
    });

    test('readPngTextChunks decodes tEXt as latin1', () {
      final Uint8List bytes = _png(<List<int>>[_ihdr(), _text('Comment', 'café'), _end()]);
      final PngTextChunk chunk = readPngTextChunks(bytes).single;
      expect(chunk.international, isFalse);
      expect(chunk.keyword, 'Comment');
      expect(chunk.text, 'café');
    });

    test('readPngTextChunks decodes iTXt as UTF-8', () {
      final Uint8List bytes = _png(<List<int>>[_ihdr(), _itxt('chara', '{"name":"莉亚"}'), _end()]);
      final PngTextChunk chunk = readPngTextChunks(bytes).single;
      expect(chunk.international, isTrue);
      expect(chunk.text, '{"name":"莉亚"}');
    });

    test('extractCharaPayload decodes Base64 JSON', () {
      final String payload = jsonEncode(<String, Object?>{'name': '莉亚', 'first_mes': '你好'});
      final Uint8List bytes = _png(<List<int>>[
        _ihdr(),
        _itxt('chara', base64.encode(utf8.encode(payload))),
        _end(),
      ]);
      expect(extractCharaPayload(bytes), payload);
    });

    test('extractCharaPayload accepts unpadded URL-safe Base64', () {
      // '>' at this offset makes the canonical Base64 contain '+'.
      const String payload = '{"name":"ab>"}';
      final String canonical = base64.encode(utf8.encode(payload));
      expect(canonical, contains('+'));
      final String urlSafe = canonical.replaceAll('+', '-').replaceAll('=', '');
      final Uint8List bytes = _png(<List<int>>[
        _ihdr(),
        _itxt('chara', urlSafe),
        _end(),
      ]);
      expect(extractCharaPayload(bytes), payload);
    });

    test('extractCharaPayload prefers chara over ccv3 and returns null when absent', () {
      final Uint8List both = _png(<List<int>>[
        _ihdr(),
        _itxt('ccv3', base64.encode(utf8.encode('{"name":"v3"}'))),
        _itxt('chara', base64.encode(utf8.encode('{"name":"v2"}'))),
        _end(),
      ]);
      expect(extractCharaPayload(both), '{"name":"v2"}');
      expect(extractCharaPayload(_png(<List<int>>[_ihdr(), _end()])), isNull);
    });
  });

  group('character cards', () {
    test('parses a V2 card and maps every field', () {
      final CharacterCard? card = parseCharacterCardJson(_v2CardJson());
      expect(card, isNotNull);
      expect(card!.specVersion, 2);
      expect(card.name, '莉亚');
      expect(card.firstMessage, '你来了。');
      expect(card.messageExample, contains('<START>'));
      expect(card.creatorNotes, '测试卡');
      expect(card.systemPrompt, '保持角色');
      expect(card.postHistoryInstructions, '不要出戏');
      expect(card.alternateGreetings, <String>['晚上好。', '又是你。']);
      expect(card.tags, <String>['fantasy', 'sword']);
      expect(card.creator, 'tester');
      expect(card.characterVersion, '1.2');
      expect(card.extra['depth_prompt'], isA<Map<String, Object?>>());
      expect(card.embeddedBook, isNotNull);
      expect(card.embeddedBook!.name, '旅店设定');
      expect(card.embeddedBook!.entries.single.keys, <String>['旅店']);
    });

    test('parses a V3 card', () {
      final String json = jsonEncode(<String, Object?>{
        'spec': 'chara_card_v3',
        'spec_version': '3.0',
        'data': <String, Object?>{'name': 'V3', 'first_mes': '你好'},
      });
      final CharacterCard? card = parseCharacterCardJson(json);
      expect(card!.specVersion, 3);
      expect(card.name, 'V3');
    });

    test('parses a bare V1 card', () {
      final CharacterCard? card = parseCharacterCardJson(_bareCardJson());
      expect(card!.specVersion, 1);
      expect(card.name, 'Bare');
      expect(card.firstMessage, 'hello');
      expect(card.systemPrompt, 'sys');
      expect(card.alternateGreetings, <String>['alt']);
      expect(card.embeddedBook, isNull);
    });

    test('malformed JSON and non-card objects return null', () {
      expect(parseCharacterCardJson('not json'), isNull);
      expect(parseCharacterCardJson('[]'), isNull);
      expect(parseCharacterCardJson('{}'), isNull);
      final List<String> warnings = <String>[];
      expect(parseCharacterCardJson('', warnings: warnings), isNull);
    });

    test('parseCharacterCardPng round-trips a card and rejects payloadless PNGs', () {
      final Uint8List bytes = _png(<List<int>>[
        _ihdr(),
        _itxt('chara', base64.encode(utf8.encode(_v2CardJson()))),
        _end(),
      ]);
      expect(parseCharacterCardPng(bytes).name, '莉亚');
      expect(
        () => parseCharacterCardPng(_png(<List<int>>[_ihdr(), _end()])),
        throwsA(isA<TavernParseException>()),
      );
    });

    test('splitSpeechExamples splits, strips prefixes and caps output', () {
      final List<String> examples = splitSpeechExamples(
        '<START>\n{{char}}: 你好\n{{user}}: 嗨<START>{{char}}: 第二段<start>{{user}}: 第三段',
      );
      expect(examples.length, 3);
      expect(examples.first, '你好\n{{user}}: 嗨');
      expect(examples[1], '第二段');
      expect(examples[2], '第三段');

      final List<String> many = splitSpeechExamples(
        List<String>.generate(10, (int i) => '<START>{{char}}: $i').join(),
      );
      expect(many.length, 8);
      expect(many.last, '7');

      final List<String> long = splitSpeechExamples(List<String>.filled(500, 'x').join());
      expect(long.single.length, 400);
    });
  });

  group('world info', () {
    test('parses the keyed-object format and maps every field', () {
      final String json = jsonEncode(<String, Object?>{
        'name': '旅店',
        'entries': <String, Object?>{
          '0': <String, Object?>{
            'key': <String>['旅店', '旅店老板'],
            'keysecondary': <String>['夜晚'],
            'content': '旅店有两层。',
            'comment': '旅店设定',
            'disable': true,
            'constant': true,
            'order': 42,
            'priority': 7,
            'prob': 80,
            'position': 1,
            'depth': 6,
            'exclude_recursion': true,
          },
          '1': <String, Object?>{
            'key': ['后门'],
            'content': '后门',
            'position': 4
          },
        },
      });
      final TavernWorldInfo? book = parseWorldInfoJson(json);
      expect(book!.name, '旅店');
      expect(book.entries.length, 2);
      final TavernLoreEntry first = book.entries.first;
      expect(first.keys, <String>['旅店', '旅店老板']);
      expect(first.secondaryKeys, <String>['夜晚']);
      expect(first.content, '旅店有两层。');
      expect(first.name, '旅店设定');
      expect(first.enabled, isFalse);
      expect(first.constant, isTrue);
      expect(first.insertionOrder, 42);
      expect(first.priority, 7);
      expect(first.probability, 80);
      expect(first.position, kLorePositionAfterChar);
      expect(first.depth, 6);
      expect(first.recursive, isFalse);
      expect(book.entries[1].position, kLorePositionAtDepth);
    });

    test('parses the array format, defaults missing fields and skips garbage', () {
      final List<String> warnings = <String>[];
      final String json = jsonEncode(<String, Object?>{
        'entries': <Object?>[
          <String, Object?>{'content': 'only content'},
          'garbage',
          <String, Object?>{'key': 'single', 'prob': 150},
        ],
      });
      final TavernWorldInfo? book = parseWorldInfoJson(json, warnings: warnings);
      expect(book!.entries.length, 2);
      final TavernLoreEntry first = book.entries.first;
      expect(first.enabled, isTrue);
      expect(first.constant, isFalse);
      expect(first.insertionOrder, 100);
      expect(first.probability, 100);
      expect(first.position, kLorePositionBeforeChar);
      expect(first.depth, 4);
      expect(first.recursive, isTrue);
      expect(book.entries.last.keys, <String>['single']);
      expect(book.entries.last.probability, 100);
      expect(warnings.single, contains('non-object'));
    });

    test('maps all five legacy positions in order', () {
      final String json = jsonEncode(<String, Object?>{
        'entries': <Object?>[
          for (int i = 0; i < 5; i++) <String, Object?>{'content': 'p$i', 'position': i},
        ],
      });
      final TavernWorldInfo book = parseWorldInfoJson(json)!;
      expect(book.entries.map((TavernLoreEntry e) => e.position).toList(), <String>[
        kLorePositionBeforeChar,
        kLorePositionAfterChar,
        kLorePositionBeforeAuthorsNote,
        kLorePositionAfterAuthorsNote,
        kLorePositionAtDepth,
      ]);
    });

    test('exportWorldInfoJson round-trips through the parser', () {
      const TavernWorldInfo original = TavernWorldInfo(
        name: '书',
        entries: <TavernLoreEntry>[
          TavernLoreEntry(
            keys: <String>['a', 'b'],
            secondaryKeys: <String>['c'],
            content: '内容',
            name: '标题',
            enabled: false,
            constant: true,
            insertionOrder: 3,
            priority: 20,
            probability: 55,
            position: kLorePositionAtDepth,
            depth: 2,
            recursive: false,
          ),
        ],
      );
      final TavernWorldInfo round = parseWorldInfoJson(exportWorldInfoJson(original))!;
      expect(round.name, '书');
      final TavernLoreEntry entry = round.entries.single;
      expect(entry.keys, <String>['a', 'b']);
      expect(entry.secondaryKeys, <String>['c']);
      expect(entry.content, '内容');
      expect(entry.name, '标题');
      expect(entry.enabled, isFalse);
      expect(entry.constant, isTrue);
      expect(entry.insertionOrder, 3);
      expect(entry.priority, 20);
      expect(entry.probability, 55);
      expect(entry.position, kLorePositionAtDepth);
      expect(entry.depth, 2);
      expect(entry.recursive, isFalse);
    });
  });

  group('presets', () {
    test('parses prompts, prompt_order and the authors note', () {
      final String json = jsonEncode(<String, Object?>{
        'name': '我的预设',
        'description': 'desc',
        'prompts': <Object?>[
          <String, Object?>{
            'identifier': 'main',
            'name': 'Main',
            'content': 'You are {{char}}',
            'role': 'system',
            'enabled': false,
            'injection_depth': 2,
            'system_prompt': true,
          },
          <String, Object?>{
            'identifier': 'chatHistory',
            'name': 'History',
            'content': '',
            'role': 'system',
            'enabled': true,
            'injection_depth': 4,
            'marker': true,
          },
        ],
        'prompt_order': <Object?>[
          <String, Object?>{
            'order': <Object?>[
              <String, Object?>{'identifier': 'chatHistory', 'enabled': true},
              <String, Object?>{'identifier': 'main', 'enabled': true},
            ],
          },
        ],
        'prefill': '{{char}}:',
        'authors_note': <String, Object?>{'content': '注意语气', 'depth': 7},
      });
      final TavernPreset? preset = parsePresetJson(json);
      expect(preset, isNotNull);
      expect(preset!.name, '我的预设');
      expect(preset.prompts.map((TavernPromptBlock p) => p.identifier).toList(), <String>[
        'chatHistory',
        'main',
      ]);
      expect(preset.prompts.first.marker, isTrue);
      expect(preset.prompts.last.enabled, isTrue); // overridden by prompt_order
      expect(preset.prompts.last.depth, 2);
      expect(preset.prompts.last.systemPrompt, isTrue);
      expect(preset.prefill, '{{char}}:');
      expect(preset.authorsNote, '注意语气');
      expect(preset.authorsNoteDepth, 7);
    });

    test('exportPresetJson round-trips', () {
      const TavernPreset original = TavernPreset(
        name: 'p',
        description: 'd',
        prompts: <TavernPromptBlock>[
          TavernPromptBlock(
            identifier: 'a',
            name: 'A',
            content: 'x',
            role: 'user',
            enabled: false,
            depth: 5,
            systemPrompt: true,
          ),
          TavernPromptBlock(identifier: 'b', name: 'B', content: 'y', marker: true),
        ],
        prefill: 'f',
        authorsNote: 'n',
        authorsNoteDepth: 6,
      );
      final TavernPreset round = parsePresetJson(exportPresetJson(original))!;
      expect(round.name, 'p');
      expect(round.description, 'd');
      expect(round.prompts.length, 2);
      expect(round.prompts.first.identifier, 'a');
      expect(round.prompts.first.role, 'user');
      expect(round.prompts.first.enabled, isFalse);
      expect(round.prompts.first.depth, 5);
      expect(round.prompts.first.systemPrompt, isTrue);
      expect(round.prompts.last.marker, isTrue);
      expect(round.prefill, 'f');
      expect(round.authorsNote, 'n');
      expect(round.authorsNoteDepth, 6);
    });

    test('malformed preset input returns null or empty with warnings', () {
      expect(parsePresetJson('nope'), isNull);
      expect(parsePresetJson('[]'), isNull);
      final List<String> warnings = <String>[];
      final TavernPreset? preset = parsePresetJson(
        jsonEncode(<String, Object?>{'prompts': 'oops'}),
        warnings: warnings,
      );
      expect(preset, isNotNull);
      expect(preset!.prompts, isEmpty);
      expect(warnings.single, contains('not a list'));
    });
  });
}
