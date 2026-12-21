// 不变式（角色卡双向兼容）：
// 1. 导出默认为 V2（`spec: chara_card_v2` + `data`），字段齐全且能被本项目解析器再读回；
// 2. 备选开场、内嵌世界书、作者/版本/标签/系统提示/历史后指令不丢失；
// 3. 未知扩展保留在 extensions 中；源卡没有创建日期时不伪造；
// 4. 带嵌入数据的 PNG 可导出并重新解析，未知字段仍在。
import 'dart:convert';
import 'dart:typed_data';

import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/tavern/character_card.dart';
import 'package:aster_rp/core/tavern/character_card_export.dart';
import 'package:aster_rp/core/tavern/png_chunks.dart';
import 'package:flutter_test/flutter_test.dart';

final DateTime _now = DateTime.utc(2026, 11, 26, 18);

/// Minimal structurally valid PNG: signature + IHDR + IEND. Pixel content is
/// irrelevant to card embedding; chunk walking is what must hold.
Uint8List _png() {
  final List<int> ihdr = <int>[
    0, 0, 0, 13, // length
    0x49, 0x48, 0x44, 0x52, // IHDR
    0, 0, 0, 32, // width
    0, 0, 0, 32, // height
    8, 6, 0, 0, 0, // bit depth, colour, compression, filter, interlace
  ];
  final int ihdrCrc = pngCrc32(<int>[...ihdr.sublist(4), ...ihdr.sublist(8)]);
  final List<int> iend = <int>[0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44];
  final int iendCrc = pngCrc32(<int>[0x49, 0x45, 0x4E, 0x44]);
  return Uint8List.fromList(<int>[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    ...ihdr,
    (ihdrCrc >> 24) & 0xFF, (ihdrCrc >> 16) & 0xFF, (ihdrCrc >> 8) & 0xFF, ihdrCrc & 0xFF,
    ...iend,
    (iendCrc >> 24) & 0xFF, (iendCrc >> 16) & 0xFF, (iendCrc >> 8) & 0xFF, iendCrc & 0xFF,
  ]);
}

Character _character({String? createDate}) => Character(
      id: 'char-1',
      worldId: 'world-1',
      name: '林合',
      role: '警探',
      persona: '雨港警局的年轻警探，习惯先看别人的手。',
      speechStyle: '寡言、克制',
      appearance: '深色风衣，左眉有一道旧疤',
      background: '她从不在雨里打伞。',
      speechExamples: const <String>['「你迟到了。」', '「别碰那把伞。」'],
      extra: <String, Object?>{
        if (createDate != null) 'createDate': createDate,
        'scenario': '1927 年雾港码头，连日暴雨',
        'systemPrompt': '保持冷硬派叙述。',
        'postHistoryInstructions': '不要替玩家做决定。',
        'creatorNotes': '作者备注：慢热。',
        'creator': 'tester',
        'characterVersion': '1.2.0',
        'tags': const <String>['noir', 'rain'],
        'firstMessage': '雨还在下。她把湿透的伞靠在门边。',
        'cardRaw': <String, Object?>{
          'name': '林合',
          'description': '旧描述',
          'scenario': '旧场景',
          'extensions': <String, Object?>{'unknown_extension': <String, Object?>{'a': 1}},
          'system_prompt': '旧系统提示',
        },
      },
    );

void main() {
  final World world = World(
    id: 'world-1',
    title: '雾港',
    premise: '雨夜的码头',
    setting: '1927 年南方港城',
    rules: '没有超自然力量',
    tone: '冷硬',
    createdAt: _now,
    updatedAt: _now,
  );

  test('V2 导出可被本项目解析器读回，主要字段与未知扩展保留', () {
    final CharacterCardExport export = CharacterCardExport(
      character: _character(),
      world: world,
      settings: const StorySettings(
        greetings: <String>['雨还在下。', '第二个开场：灯灭了。'],
      ),
      lore: <LoreEntry>[
        LoreEntry(
          id: 'l1',
          worldId: 'world-1',
          title: '码头',
          content: '雾里能看见码头边的灯。',
          keys: const <String>['码头'],
          priority: 4,
        ),
      ],
    );
    final String json = export.toJson();
    final Map<String, Object?> root = jsonDecode(json) as Map<String, Object?>;
    expect(root['spec'], 'chara_card_v2');
    expect((root['data']! as Map<String, Object?>)['spec_version'], isNull,
        reason: 'V2 的 spec 只应在顶层，data 里不应重复');

    final CharacterCard? parsed = parseCharacterCardJson(json);
    expect(parsed, isNotNull);
    expect(parsed!.name, '林合');
    expect(parsed.description, contains('年轻警探'));
    expect(parsed.scenario, '1927 年雾港码头，连日暴雨');
    expect(parsed.firstMessage, '雨还在下。');
    expect(parsed.alternateGreetings, contains('第二个开场：灯灭了。'));
    expect(parsed.messageExample, contains('你迟到了'));
    expect(parsed.systemPrompt, '保持冷硬派叙述。');
    expect(parsed.postHistoryInstructions, '不要替玩家做决定。');
    expect(parsed.creatorNotes, '作者备注：慢热。');
    expect(parsed.creator, 'tester');
    expect(parsed.characterVersion, '1.2.0');
    expect(parsed.tags, containsAll(<String>['noir', 'rain']));
    expect(parsed.embeddedBook, isNotNull);
    expect(parsed.embeddedBook!.entries.single.content, contains('码头'));
    expect(parsed.extra['unknown_extension'], isNotNull,
        reason: '未知扩展不能静默丢弃');
    expect(parsed.extra['aster'], isNotNull, reason: '应用内信息进入明确的命名空间');
    expect(parsed.specVersion, 2);
  });

  test('源卡没有创建日期时不伪造；有则保留', () {
    final CharacterCardExport without = CharacterCardExport(
      character: _character(),
      world: world,
    );
    final Map<String, Object?> data =
        (jsonDecode(without.toJson()) as Map<String, Object?>)['data']! as Map<String, Object?>;
    expect(data.containsKey('create_date'), isFalse);

    final CharacterCardExport withDate = CharacterCardExport(
      character: _character(createDate: '2025-01-02'),
      world: world,
    );
    final Map<String, Object?> data2 =
        (jsonDecode(withDate.toJson()) as Map<String, Object?>)['data']! as Map<String, Object?>;
    expect(data2['create_date'], '2025-01-02');
  });

  test('导出带嵌入数据的 PNG，可重新解析出同一张卡', () {
    final CharacterCardExport export = CharacterCardExport(
      character: _character(),
      world: world,
      settings: const StorySettings(greetings: <String>['雨还在下。', '第二个开场。']),
    );
    final Uint8List png = export.toPng(_png());
    final List<PngTextChunk> chunks = readPngTextChunks(png);
    expect(chunks.map((PngTextChunk e) => e.keyword), contains('chara'));

    final CharacterCard card = parseCharacterCardPng(png);
    expect(card.name, '林合');
    expect(card.alternateGreetings, contains('第二个开场。'));
    expect(card.extra['unknown_extension'], isNotNull);

    // Re-exporting must not accumulate duplicate chara chunks.
    final Uint8List second = export.toPng(png);
    final int count = readPngTextChunks(second)
        .where((PngTextChunk e) => e.keyword.toLowerCase() == 'chara')
        .length;
    expect(count, 1, reason: '重复导出不应留下两个互相竞争的 chara 块');
  });

  test('V3 导出仍是同一个 data，且顶层 spec 为 chara_card_v3', () {
    final CharacterCardExport export = CharacterCardExport(
      character: _character(),
      world: world,
    );
    final Map<String, Object?> root =
        jsonDecode(export.toJson(v3: true)) as Map<String, Object?>;
    expect(root['spec'], 'chara_card_v3');
    expect((root['data']! as Map<String, Object?>)['name'], '林合');
    final CharacterCard? parsed = parseCharacterCardJson(export.toJson(v3: true));
    expect(parsed?.name, '林合');
  });

  test('ProviderCapabilities JSON 往返保留新能力字段', () {
    const ProviderCapabilities caps = ProviderCapabilities(
      imageGeneration: true,
      imageToImage: true,
      characterReference: true,
      negativePrompt: false,
      seedControl: false,
      sizeControl: true,
      maxReferenceImages: 3,
    );
    final ProviderCapabilities back = ProviderCapabilities.fromJson(caps.toJson());
    expect(back.imageToImage, isTrue);
    expect(back.characterReference, isTrue);
    expect(back.negativePrompt, isFalse);
    expect(back.seedControl, isFalse);
    expect(back.sizeControl, isTrue);
    expect(back.maxReferenceImages, 3);
  });
}
