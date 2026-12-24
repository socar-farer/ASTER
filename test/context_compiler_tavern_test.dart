import 'package:flutter_test/flutter_test.dart';

import 'package:aster_rp/core/context/context_compiler.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/preset.dart';
import 'package:aster_rp/core/domain/preset_plan.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/style.dart';
import 'package:aster_rp/core/domain/world.dart';

final DateTime t0 = DateTime.utc(2026, 12, 24, 12);
const ContextCompiler compiler = ContextCompiler();

final World world = World(
  id: 'w1',
  title: '雾港',
  premise: '世界前提WORLD_PREMISE',
  setting: '世界设定WORLD_SETTING',
  rules: '世界规则WORLD_RULES',
  tone: '阴冷',
  createdAt: DateTime.utc(2026, 12, 24, 12),
  updatedAt: DateTime.utc(2026, 12, 24, 12),
);

const Persona persona = Persona(
  id: 'p1',
  worldId: 'w1',
  name: '旅人',
  description: '玩家身份PERSONA_DESC',
);

const Character castChar = Character(
  id: 'c1',
  worldId: 'w1',
  name: '林合',
  persona: '角色persona字段不得混入personaDescription',
  background: 'SECRET_CHARACTER_BACKGROUND不得混入personaDescription',
);

const CharacterPromptFields baseCard = CharacterPromptFields(
  name: '林合',
  description: '角色描述CARD_DESC完整内容',
  personality: '角色性格CARD_PERSONALITY完整内容',
  scenario: '角色场景CARD_SCENARIO',
  mesExample: '<START>\n{{user}}: 你好\n{{char}}: 别站在雨里。',
);

Story storyOf({
  int maxContextTokens = 30000,
  int reservedOutputTokens = 500,
  PromptMode promptMode = PromptMode.tavernCompat,
  bool allowModelStateWrites = true,
  StateWriteMode stateWriteMode = StateWriteMode.autoCommit,
  CharacterIntakeMode characterIntakeMode = CharacterIntakeMode.off,
  String cardSystemPromptMode = 'mergeWithMain',
  String authorNoteRole = 'system',
  int authorNoteDepth = 4,
  String prefillPolicy = 'mapAssistant',
  int pacing = 5,
}) =>
    Story(
      id: 's1',
      worldId: 'w1',
      title: '第三个雨夜',
      personaId: 'p1',
      createdAt: t0,
      updatedAt: t0,
      settings: StorySettings(
        maxContextTokens: maxContextTokens,
        reservedOutputTokens: reservedOutputTokens,
        promptMode: promptMode,
        allowModelStateWrites: allowModelStateWrites,
        stateWriteMode: stateWriteMode,
        characterIntakeMode: characterIntakeMode,
        cardSystemPromptMode: cardSystemPromptMode,
        authorNoteRole: authorNoteRole,
        authorNoteDepth: authorNoteDepth,
        prefillPolicy: prefillPolicy,
        pacing: pacing,
      ),
    );

Message messageOf(
  int seq,
  String content, {
  MessageRole role = MessageRole.user,
  String? characterId,
}) =>
    Message(
      id: 'm$seq',
      storyId: 's1',
      branchId: 'b1',
      seq: seq,
      role: role,
      content: content,
      characterId: characterId,
      createdAt: t0,
    );

PresetPromptBlock markerOf(
  String key, {
  bool enabled = true,
  String role = 'system',
  String? name,
}) =>
    PresetPromptBlock(
      identifier: key,
      name: name ?? key,
      role: role,
      enabled: enabled,
      isMarker: true,
      marker: key,
    );

List<PresetPromptBlock> fullMarkers() => <PresetPromptBlock>[
      markerOf('worldInfoBefore'),
      markerOf('charDescription'),
      markerOf('charPersonality'),
      markerOf('scenario'),
      markerOf('worldInfoAfter'),
      markerOf('dialogueExamples'),
      markerOf('personaDescription'),
      markerOf('chatHistory'),
    ];

PresetPromptPlan planOf(
  List<PresetPromptBlock> blocks, {
  String authorsNote = '',
  int authorsNoteDepth = 4,
  String authorsNoteRole = 'system',
  String prefill = '',
  List<PresetPromptBlock> unlisted = const <PresetPromptBlock>[],
}) =>
    PresetPromptPlan(
      blocks: blocks,
      unlistedBlocks: unlisted,
      promptOrder: <String>[for (final PresetPromptBlock b in blocks) b.identifier],
      authorsNote: authorsNote,
      authorsNoteDepth: authorsNoteDepth,
      authorsNoteRole: authorsNoteRole,
      prefill: prefill,
    );

CompileRequest reqOf({
  Story? story,
  PresetPromptPlan? plan,
  CharacterPromptFields? card = baseCard,
  List<Message> transcript = const <Message>[],
  String playerInput = '本轮输入PLAYER_INPUT',
  List<LoreEntry> lore = const <LoreEntry>[],
  List<MemoryRecord> memories = const <MemoryRecord>[],
  StyleProfile? style,
  Set<String> disabledPresetBlockIds = const <String>{},
  Set<String> disabledBlockSources = const <String>{},
  bool providerNativePrefill = false,
  String? directorNote,
  String outlineDigest = '',
  Character? activeSpeaker,
  StoryState? state,
}) =>
    CompileRequest(
      story: story ?? storyOf(),
      world: world,
      characters: const <Character>[castChar],
      persona: persona,
      state: state ??
          StoryState(<String, Object?>{
            'scene': <String, Object?>{'location': '码头'},
          }, revision: 7),
      transcript: transcript,
      playerInput: playerInput,
      lore: lore,
      memories: memories,
      style: style,
      presetPlan: plan,
      primaryCard: card,
      disabledPresetBlockIds: disabledPresetBlockIds,
      disabledBlockSources: disabledBlockSources,
      providerNativePrefill: providerNativePrefill,
      directorNote: directorNote,
      outlineDigest: outlineDigest,
      activeSpeaker: activeSpeaker,
      nextSeq: 99,
    );

void expectItemsMatchMessages(CompiledPrompt p) {
  final List<CompiledPromptItem> live = p.items
      .where((CompiledPromptItem e) =>
          e.decision == BlockDecision.kept || e.decision == BlockDecision.trimmed)
      .toList(growable: false);
  expect(live.length, p.messages.length, reason: 'kept/trimmed items 数量必须与 messages 完全一致');
  for (int i = 0; i < live.length; i += 1) {
    final PromptMessage mapped = live[i].toMessage();
    expect(mapped.role, p.messages[i].role, reason: '第 $i 条 role 不一致');
    expect(mapped.content, p.messages[i].content, reason: '第 $i 条 content 不一致');
    expect(mapped.name, p.messages[i].name, reason: '第 $i 条 name 不一致');
  }
}

int msgIndexOf(CompiledPrompt p, String needle) =>
    p.messages.indexWhere((PromptMessage m) => m.content.contains(needle));

CompiledPromptItem itemById(CompiledPrompt p, String id) =>
    p.items.firstWhere((CompiledPromptItem e) => e.identifier == id);

void main() {
  group('1. prompt_order 主干、marker 锚点、role 与深度顺序', () {
    test('主干顺序、marker 映射、persona 纯净、role 保留、jailbreak 尾部、atDepth 与 injectionOrder', () {
      const PresetPromptBlock dUser = PresetPromptBlock(
        identifier: 'dUser',
        name: '深度用户块',
        content: 'AT_DEPTH_USER_BODY',
        role: 'user',
        atDepth: true,
        depth: 3,
        injectionOrder: 1,
      );
      const PresetPromptBlock dAsst = PresetPromptBlock(
        identifier: 'dAsst',
        name: '深度助手块',
        content: 'AT_DEPTH_ASSISTANT_BODY',
        role: 'assistant',
        atDepth: true,
        depth: 3,
        injectionOrder: 5,
      );
      const PresetPromptBlock userInline = PresetPromptBlock(
        identifier: 'uInline',
        name: '用户角色块',
        content: 'INLINE_USER_ROLE_BODY',
        role: 'user',
        systemPrompt: true, // systemPrompt 标志不覆盖显式 role
      );
      final PresetPromptBlock unlisted = const PresetPromptBlock(
        identifier: 'unlistedBlock',
        name: '未入order块',
        content: 'UNLISTED_CONTENT_SHOULD_NOT_SEND',
      );
      final List<PresetPromptBlock> blocks = <PresetPromptBlock>[
        const PresetPromptBlock(identifier: 'main', name: '主提示', content: 'MAIN_SENTINEL_A'),
        markerOf('worldInfoBefore'),
        markerOf('charDescription'),
        markerOf('charPersonality'),
        markerOf('scenario'),
        markerOf('worldInfoAfter'),
        markerOf('dialogueExamples'),
        markerOf('personaDescription'),
        userInline,
        markerOf('chatHistory'),
        dUser,
        dAsst,
        const PresetPromptBlock(
          identifier: 'jailbreak',
          name: '越狱',
          content: 'JAILBREAK_SENTINEL_A',
          role: 'user',
        ),
      ];
      // 把 4 个额外非深度块放在前面以便验证顺序，同时主顺序明确：
      final List<PresetPromptBlock> ordered = <PresetPromptBlock>[
        blocks[0],
        ...blocks.sublist(1, 8),
        ...blocks.sublist(8),
      ];

      final List<Message> transcript = <Message>[
        messageOf(1, 'HIST_ONE_1'),
        messageOf(2, 'HIST_TWO_2', role: MessageRole.character, characterId: 'c1'),
        messageOf(3, 'HIST_THREE_3'),
        messageOf(4, 'HIST_FOUR_4', role: MessageRole.character, characterId: 'c1'),
        messageOf(5, 'HIST_FIVE_5', role: MessageRole.narrator),
        messageOf(6, 'HIST_SIX_6'),
      ];
      final CompiledPrompt p = compiler.compile(reqOf(
        story: storyOf(stateWriteMode: StateWriteMode.off, allowModelStateWrites: false),
        plan: planOf(ordered, unlisted: <PresetPromptBlock>[unlisted]),
        transcript: transcript,
        lore: const <LoreEntry>[
          LoreEntry(
            id: 'lb',
            worldId: 'w1',
            title: '前置词条',
            content: 'LORE_BEFORE_CONTENT',
            constant: true,
            position: kLorePosBeforeChar,
            injectionRole: 'user',
          ),
          LoreEntry(
            id: 'la',
            worldId: 'w1',
            title: '后置词条',
            content: 'LORE_AFTER_CONTENT',
            constant: true,
            position: kLorePosAfterChar,
            injectionRole: 'assistant',
          ),
        ],
      ));

      expectItemsMatchMessages(p);

      // main 在 charDescription 前（fixture 顺序）。
      final int mainIdx = msgIndexOf(p, 'MAIN_SENTINEL_A');
      final int descIdx = msgIndexOf(p, '角色描述CARD_DESC完整内容');
      expect(mainIdx, isNonNegative);
      expect(descIdx, greaterThan(mainIdx));

      // lore before/after 映射与 role、budgetProtected。
      final int loreBeforeIdx = msgIndexOf(p, 'LORE_BEFORE_CONTENT');
      final int loreAfterIdx = msgIndexOf(p, 'LORE_AFTER_CONTENT');
      expect(loreBeforeIdx, greaterThan(mainIdx));
      expect(loreAfterIdx, greaterThan(msgIndexOf(p, 'CARD_SCENARIO')));
      expect(p.messages[loreBeforeIdx].role, 'user');
      expect(p.messages[loreAfterIdx].role, 'assistant');
      final CompiledPromptItem beforeLoreItem =
          p.items.firstWhere((CompiledPromptItem e) => e.source == 'lore:前置词条');
      expect(beforeLoreItem.label, '前置词条');
      expect(beforeLoreItem.kind, 'lore');
      // P-05: constant lore is protected from silent budget eviction.
      expect(beforeLoreItem.protectedBlock, isTrue);

      // charDescription / charPersonality / scenario / dialogueExamples / personaDescription。
      expect(itemById(p, 'charDescription').text, contains('CARD_DESC完整内容'));
      expect(itemById(p, 'charDescription').protectedBlock, isFalse);
      expect(itemById(p, 'charPersonality').text, '角色性格CARD_PERSONALITY完整内容');
      expect(itemById(p, 'charPersonality').protectedBlock, isTrue);
      final CompiledPromptItem scenItem = itemById(p, 'scenario');
      expect(scenItem.text.indexOf('CARD_SCENARIO'),
          lessThan(scenItem.text.indexOf('世界前提WORLD_PREMISE')),
          reason: '卡 scenario 在前，世界 premise/setting 补充在后');
      expect(scenItem.text, contains('世界设定WORLD_SETTING'));
      expect(scenItem.text, isNot(contains('WORLD_RULES')),
          reason: 'world.rules 走显式 worldRules 槽，不混进 scenario');

      final CompiledPromptItem mesItem = itemById(p, 'dialogueExamples');
      expect(mesItem.text, contains('<START>'));
      expect(mesItem.text, contains('旅人: 你好'));
      expect(mesItem.text, contains('林合: 别站在雨里。'));
      expect(mesItem.protectedBlock, isTrue);
      expect(mesItem.source, 'card.mesExample');

      final CompiledPromptItem personaItem = itemById(p, 'personaDescription');
      expect(personaItem.text, '玩家身份PERSONA_DESC');
      expect(personaItem.source, 'persona.description');
      expect(personaItem.text, isNot(contains('CARD_DESC')));
      expect(personaItem.text, isNot(contains('SECRET_CHARACTER_BACKGROUND')));
      expect(personaItem.text, isNot(contains('角色persona字段')));
      expect(itemById(p, 'charDescription').text, isNot(contains('PERSONA_DESC')));

      // worldRules 显式槽：worldInfoBefore 内容之后。
      final CompiledPromptItem worldRulesItem = itemById(p, 'worldRules');
      expect(worldRulesItem.source, 'worldRules');
      expect(worldRulesItem.text, '世界规则WORLD_RULES');
      expect(worldRulesItem.protectedBlock, isFalse);
      final int worldRulesIdx = msgIndexOf(p, '世界规则WORLD_RULES');
      expect(worldRulesIdx, greaterThan(loreBeforeIdx));
      expect(worldRulesIdx, lessThan(descIdx));

      // 非 system 普通预设块 role 原样保留（systemPrompt 不篡改 role）。
      final int inlineIdx = msgIndexOf(p, 'INLINE_USER_ROLE_BODY');
      expect(inlineIdx, isNonNegative);
      expect(p.messages[inlineIdx].role, 'user');

      // jailbreak 在 chatHistory 后 -> 在历史与 playerInput 之后。
      final int jailIdx = msgIndexOf(p, 'JAILBREAK_SENTINEL_A');
      final int inputIdx = msgIndexOf(p, '本轮输入PLAYER_INPUT');
      final int hist1Idx = msgIndexOf(p, 'HIST_ONE_1');
      final int hist6Idx = msgIndexOf(p, 'HIST_SIX_6');
      expect(inputIdx, greaterThan(hist6Idx));
      expect(jailIdx, greaterThan(inputIdx));
      expect(p.messages[jailIdx].role, 'user');
      expect(inputIdx, greaterThan(hist1Idx));

      // playerInput 只出现一次。
      final int inputOccurrences =
          p.messages.where((PromptMessage m) => m.content.contains('本轮输入PLAYER_INPUT')).length;
      expect(inputOccurrences, 1);

      // atDepth：chatLen = 6 历史 + 1 playerInput = 7，depth 3 -> 基序列索引 4。
      // dUser(order 1) 在 dAsst(order 5) 前，role 保留 user / assistant。
      final int dUserMsgIdx = msgIndexOf(p, 'AT_DEPTH_USER_BODY');
      final int dAsstMsgIdx = msgIndexOf(p, 'AT_DEPTH_ASSISTANT_BODY');
      expect(dUserMsgIdx, hist1Idx + 4);
      expect(dAsstMsgIdx, hist1Idx + 5);
      expect(p.messages[dUserMsgIdx].role, 'user');
      expect(p.messages[dAsstMsgIdx].role, 'assistant');
      expect(dUserMsgIdx, greaterThan(hist1Idx));
      expect(dAsstMsgIdx, lessThan(inputIdx));
      expect(dAsstMsgIdx, lessThan(jailIdx));

      // unlistedBlocks 不进 messages，但在 items 标 not_in_prompt_order。
      expect(msgIndexOf(p, 'UNLISTED_CONTENT_SHOULD_NOT_SEND'), -1);
      final CompiledPromptItem unlistedItem = itemById(p, 'unlistedBlock');
      expect(unlistedItem.decision, BlockDecision.dropped);
      expect(unlistedItem.reason, 'not_in_prompt_order');
      expect(unlistedItem.tokens, 0);
      expect(unlistedItem.originalTokens, greaterThan(0));
    });

    test('tavernCompat 且 presetPlan==null 时使用内置默认 plan（不塞中文 guardrails）', () {
      final CompiledPrompt p = compiler.compile(reqOf(
        story: storyOf(),
        plan: null,
        transcript: <Message>[messageOf(1, '默认历史一')],
      ));
      expect(msgIndexOf(p, 'You are a roleplay narrator. Continue the story naturally.'), 0);
      expect(msgIndexOf(p, '默认历史一'), isNonNegative);
      expect(p.missingMarkers, isEmpty);
      final String all = p.messages.map((PromptMessage m) => m.content).join('\n');
      expect(all, isNot(contains('互动小说的叙述引擎')));
      expectItemsMatchMessages(p);
    });
  });

  group('2. 作者注 authorsNote 深度与 role', () {
    test('按 settings.authorNoteRole 与 authorsNoteDepth 注入，不出现在前缀末尾', () {
      final Story story = storyOf(authorNoteRole: 'user', authorNoteDepth: 4);
      final Preset preset = Preset(
        id: 'p_note',
        name: '作者注预设',
        authorsNote: '作者注AUTHOR_NOTE_TOKEN内容',
        authorsNoteDepth: 4,
        promptOrder: const <String>['main', 'chatHistory'],
        blocks: const <PresetBlock>[
          PresetBlock(identifier: 'main', name: '主提示', content: 'NOTE_MAIN_BLOCK'),
          PresetBlock(identifier: 'chatHistory', name: '历史', marker: 'chatHistory'),
        ],
        createdAt: t0,
        updatedAt: t0,
      );
      final PresetPromptPlan plan =
          PresetPromptPlan.fromPreset(preset, authorNoteRole: story.settings.authorNoteRole);
      final List<Message> hist = <Message>[
        for (int i = 1; i <= 10; i += 1)
          messageOf(i, 'AUTH_HIST_$i', role: i.isOdd ? MessageRole.user : MessageRole.narrator),
      ];
      final CompiledPrompt p = compiler.compile(reqOf(
        story: story,
        plan: plan,
        card: null,
        transcript: hist,
        playerInput: 'AUTH_PLAYER_LAST',
      ));
      expectItemsMatchMessages(p);
      final int firstHistIdx = msgIndexOf(p, 'AUTH_HIST_1');
      final int noteIdx = msgIndexOf(p, '作者注AUTHOR_NOTE_TOKEN内容');
      expect(noteIdx, firstHistIdx + (11 - 4),
          reason: '10 历史 + 1 playerInput = 11，depth 4 落在聊天序列本地索引 7');
      expect(p.messages[noteIdx].role, 'user');
      final CompiledPromptItem noteItem = itemById(p, 'authors_note');
      expect(noteItem.kind, 'authorNote');
      expect(noteItem.source, 'preset.authors_note');
      expect(noteItem.label, 'authors_note');
      expect(noteItem.depth, 4);
      expect(noteItem.protectedBlock, isFalse);
      // 前缀（chatHistory 前）不包含作者注。
      for (int i = 0; i < firstHistIdx; i += 1) {
        expect(p.messages[i].content, isNot(contains('AUTHOR_NOTE_TOKEN')));
      }
      expect(p.messages[firstHistIdx - 1].content, isNot(contains('AUTHOR_NOTE_TOKEN')));
    });

    test('作者注深度超出历史长度时放 chatHistory 最前并给出 warning', () {
      final Story story = storyOf(authorNoteRole: 'assistant');
      final PresetPromptPlan plan = planOf(
        <PresetPromptBlock>[
          const PresetPromptBlock(identifier: 'main', name: '主', content: 'DEEP_NOTE_MAIN'),
          markerOf('chatHistory'),
        ],
        authorsNote: '超深作者注DEEP_NOTE_BODY',
        authorsNoteDepth: 99,
        authorsNoteRole: story.settings.authorNoteRole,
      );
      final CompiledPrompt p = compiler.compile(reqOf(
        story: story,
        plan: plan,
        card: null,
        transcript: <Message>[messageOf(1, 'DEEP_H1'), messageOf(2, 'DEEP_H2')],
      ));
      final int noteIdx = msgIndexOf(p, '超深作者注DEEP_NOTE_BODY');
      final int h1Idx = msgIndexOf(p, 'DEEP_H1');
      expect(noteIdx, isNonNegative);
      expect(noteIdx, lessThan(h1Idx), reason: '超深作者注必须在所有历史消息之前（chatHistory 最前）');
      expect(noteIdx, greaterThan(msgIndexOf(p, 'DEEP_NOTE_MAIN')),
          reason: '仍在预设前缀之后、chatHistory 内部最前');
      expect(p.messages[noteIdx].role, 'assistant');
      expect(p.trace.warnings.any((String w) => w.contains('depth 超出历史长度') && w.contains('最前')),
          isTrue);
      expect(itemById(p, 'authors_note').reason, 'depth_exceeds_history_front');
    });
  });

  group('3. 卡片字段 system_prompt / post_history / depth_prompt / mesExample', () {
    const CharacterPromptFields fullCard = CharacterPromptFields(
      name: '林合',
      description: '卡描述',
      personality: '卡性格',
      scenario: '卡场景',
      systemPrompt: '卡片SYSTEM_PROMPT正文',
      postHistoryInstructions: '卡片POST_HISTORY正文',
      depthPrompt: '卡片DEPTH_PROMPT正文',
      depthPromptDepth: 5,
      depthPromptRole: 'assistant',
      postHistoryDepth: 2,
      postHistoryRole: 'user',
    );

    test('mergeWithMain：独立块紧随 main 且不覆盖 main，protected=true', () {
      final CompiledPrompt p = compiler.compile(reqOf(
        plan: planOf(<PresetPromptBlock>[
          const PresetPromptBlock(identifier: 'main', name: '主', content: 'ORIGINAL_MAIN_TEXT'),
          markerOf('chatHistory'),
        ]),
        card: fullCard,
      ));
      final int mainIdx = msgIndexOf(p, 'ORIGINAL_MAIN_TEXT');
      final int cardSysIdx = msgIndexOf(p, '卡片SYSTEM_PROMPT正文');
      expect(mainIdx, isNonNegative);
      expect(cardSysIdx, mainIdx + 1, reason: 'mergeWithMain 独立块紧随 main');
      expect(itemById(p, 'cardSystemPrompt').protectedBlock, isTrue);
      expect(itemById(p, 'cardSystemPrompt').source, 'card.systemPrompt');
    });

    test('replaceMain：替换 main 文本（含 plan 无 main 块时的回退）', () {
      final CompiledPrompt p = compiler.compile(reqOf(
        story: storyOf(cardSystemPromptMode: 'replaceMain'),
        plan: planOf(<PresetPromptBlock>[
          const PresetPromptBlock(identifier: 'main', name: '主', content: 'ORIGINAL_MAIN_TEXT'),
          markerOf('chatHistory'),
        ]),
        card: fullCard,
      ));
      expect(msgIndexOf(p, '卡片SYSTEM_PROMPT正文'), isNonNegative);
      expect(msgIndexOf(p, 'ORIGINAL_MAIN_TEXT'), -1);
      expect(
          p.trace.entries.any((TraceEntry e) =>
              e.source == 'card.systemPrompt' && e.decision == BlockDecision.kept),
          isTrue);

      final CompiledPrompt noMain = compiler.compile(reqOf(
        story: storyOf(cardSystemPromptMode: 'replaceMain'),
        plan: planOf(<PresetPromptBlock>[markerOf('chatHistory')]),
        card: fullCard,
      ));
      expect(noMain.messages.first.content, '卡片SYSTEM_PROMPT正文');
      expectItemsMatchMessages(noMain);
    });

    test('post_history_instructions protected 且深度/role 生效；depth_prompt 按指定 role 精确注入', () {
      final CompiledPrompt p = compiler.compile(reqOf(
        plan: planOf(<PresetPromptBlock>[markerOf('chatHistory')]),
        card: fullCard,
        transcript: <Message>[
          for (int i = 1; i <= 12; i += 1)
            messageOf(i, 'PH_BASE_HIST_$i',
                role: i.isOdd ? MessageRole.user : MessageRole.narrator),
        ],
        playerInput: 'PH_BASE_INPUT',
      ));
      expectItemsMatchMessages(p);

      // chatLen = 12 + 1 = 13。
      final CompiledPromptItem phItem = itemById(p, 'cardPostHistory');
      expect(phItem.label, 'post_history_instructions');
      expect(phItem.source, 'card.post_history_instructions');
      expect(phItem.kind, 'character');
      expect(phItem.protectedBlock, isTrue);
      expect(phItem.depth, 2);
      expect(phItem.role, 'user');
      final int phMsgIdx = msgIndexOf(p, '卡片POST_HISTORY正文');
      expect(p.messages[phMsgIdx].role, 'user');

      final CompiledPromptItem dpItem = itemById(p, 'cardDepthPrompt');
      expect(dpItem.label, 'depth_prompt');
      expect(dpItem.source, 'card.depth_prompt');
      expect(dpItem.protectedBlock, isFalse);
      expect(dpItem.depth, 5);
      expect(dpItem.role, 'assistant');
      final int dpMsgIdx = msgIndexOf(p, '卡片DEPTH_PROMPT正文');
      expect(p.messages[dpMsgIdx].role, 'assistant', reason: 'depth_prompt role 不被改成 system');

      // 用基序列消息计数验证精确深度：post_history 之后恰有 2 条基序列消息。
      int baseAfter(int msgIdx) {
        return p.messages.sublist(msgIdx + 1).where((PromptMessage m) {
          return m.content.startsWith('PH_BASE_HIST_') || m.content == 'PH_BASE_INPUT';
        }).length;
      }

      expect(baseAfter(phMsgIdx), 2, reason: 'depth=2 -> 其后恰有 2 条基序列聊天消息');
      expect(baseAfter(dpMsgIdx), 5, reason: 'depth=5 -> 其后恰有 5 条基序列聊天消息');

      // 默认回退到 settings.authorNoteDepth / authorNoteRole。
      const CharacterPromptFields fallbackCard = CharacterPromptFields(
        name: '林合',
        depthPrompt: '回退DEPTH_PROMPT',
        postHistoryInstructions: '回退POST_HISTORY',
      );
      final CompiledPrompt fb = compiler.compile(reqOf(
        story: storyOf(authorNoteDepth: 3, authorNoteRole: 'assistant'),
        plan: planOf(<PresetPromptBlock>[markerOf('chatHistory')]),
        card: fallbackCard,
        transcript: <Message>[
          for (int i = 1; i <= 8; i += 1) messageOf(i, 'FB_H_$i'),
        ],
      ));
      expect(itemById(fb, 'cardDepthPrompt').depth, 3);
      expect(itemById(fb, 'cardDepthPrompt').role, 'assistant');
      expect(itemById(fb, 'cardPostHistory').depth, 3);
      expect(itemById(fb, 'cardPostHistory').role, 'assistant');
    });

    test('mesExample 超 1000 字含 <START> 与宏完整不截断、不替换为其它字段', () {
      final String longMes = '<START>\n{{user}}: 第一句\n{{char}}: 第二句\n'
          '${List<String>.filled(80, '对话示例完整长行 mes example line without clipping.').join('\n')}\n'
          '<START>\n{{char}}: 末尾标记MES_TAIL_UNCUT';
      expect(longMes.length, greaterThan(1000));
      final CompiledPrompt p = compiler.compile(reqOf(
        plan: planOf(<PresetPromptBlock>[markerOf('dialogueExamples'), markerOf('chatHistory')]),
        card: CharacterPromptFields(name: '林合', mesExample: longMes),
      ));
      final CompiledPromptItem item = itemById(p, 'dialogueExamples');
      expect(item.protectedBlock, isTrue);
      expect(item.text.length, greaterThan(1000));
      expect(item.text, contains('<START>'));
      expect(item.text, contains('MES_TAIL_UNCUT'));
      expect(item.text, contains('旅人: 第一句'));
      expect(item.text, contains('林合: 第二句'),
          reason: '无 activeSpeaker 时 {{char}} 回退 primaryCard.name');
      expect(item.text, isNot(contains('{{char}}')));
      expect(item.text, isNot(contains('{{user}}')));
      final String msgText = p.messages
          .firstWhere(
            (PromptMessage m) => m.content.contains('MES_TAIL_UNCUT'),
          )
          .content;
      expect(msgText, item.text);
    });
  });

  group('4. tavernCompat 让位与 state/cast 契约开关', () {
    const StyleProfile style = StyleProfile(
      id: 'st1',
      name: '冷雨风格',
      narrativeStyle: 'STYLE_GUIDE_MARKER不应注入',
      bannedPhrases: <String>['禁用词STYLE_BAN'],
    );

    test('tavernCompat 不注入 guardrails / outlineFree / pacing / styleGuide', () {
      final CompiledPrompt p = compiler.compile(reqOf(
        story: storyOf(pacing: 2),
        plan: planOf(<PresetPromptBlock>[markerOf('chatHistory')]),
        style: style,
        playerInput: '禁用词STYLE_BAN测试',
      ));
      final String all = p.messages.map((PromptMessage m) => m.content).join('\n');
      expect(all, isNot(contains('互动小说的叙述引擎')));
      expect(all, isNot(contains('【无大纲叙事引导】')));
      expect(all, isNot(contains('【推进速度】')));
      expect(all, isNot(contains('写作风格：')));
      expect(all, isNot(contains('STYLE_GUIDE_MARKER不应注入')));
      // style bannedPhrases 也不经由 _guardrails 混入。
      expect(itemById(p, 'state_contract').protectedBlock, isFalse);
    });

    test('stateWriteMode.off 或 allowModelStateWrites=false 时不注入 state 契约并标 state_off', () {
      for (final Story st in <Story>[
        storyOf(stateWriteMode: StateWriteMode.off, allowModelStateWrites: true),
        storyOf(stateWriteMode: StateWriteMode.autoCommit, allowModelStateWrites: false),
      ]) {
        final CompiledPrompt p = compiler.compile(reqOf(
          story: st,
          plan: planOf(<PresetPromptBlock>[markerOf('chatHistory')]),
          transcript: <Message>[
            messageOf(1, '模型旧输出正文\n```state\n{"ops":[]}\n```', role: MessageRole.narrator),
          ],
        ));
        final String all = p.messages.map((PromptMessage m) => m.content).join('\n');
        expect(all, isNot(contains('```state')), reason: '契约与历史脏 state 围栏都不进入发送消息');
        expect(all, isNot(contains('baseRevision')));
        final CompiledPromptItem it = itemById(p, 'state_contract');
        expect(it.source, 'state.contract');
        expect(it.decision, BlockDecision.dropped);
        expect(it.reason, 'state_off');
        expect(it.tokens, 0);
        expect(it.originalTokens, greaterThan(0));
        expect(
          p.trace.entries.any((TraceEntry e) =>
              e.source == 'state.contract' &&
              e.decision == BlockDecision.dropped &&
              e.reason == 'state_off'),
          isTrue,
        );
      }
    });

    test('默认开启时 state_contract 独立非 required 非 protected 且不含 cast 契约；cast 开关独立', () {
      final CompiledPrompt p = compiler.compile(reqOf(
        story: storyOf(characterIntakeMode: CharacterIntakeMode.off),
        plan: planOf(<PresetPromptBlock>[markerOf('chatHistory')]),
      ));
      expect(msgIndexOf(p, '```state'), isNonNegative);
      final CompiledPromptItem sc = itemById(p, 'state_contract');
      expect(sc.kind, 'contract');
      expect(sc.protectedBlock, isFalse);
      expect(sc.text, isNot(contains('```cast')));
      expect(msgIndexOf(p, '```cast'), -1, reason: 'intake off 时即使 state on 也不输出 cast 契约');

      // state off + intake ask -> 只注入 cast_contract。
      final CompiledPrompt onlyCast = compiler.compile(reqOf(
        story: storyOf(
          stateWriteMode: StateWriteMode.off,
          characterIntakeMode: CharacterIntakeMode.ask,
        ),
        plan: planOf(<PresetPromptBlock>[markerOf('chatHistory')]),
      ));
      expect(msgIndexOf(p, '```state'), isNonNegative);
      expect(onlyCast.messages.any((PromptMessage m) => m.content.contains('```state')), isFalse);
      expect(onlyCast.messages.any((PromptMessage m) => m.content.contains('```cast')), isTrue);
      final CompiledPromptItem cc = itemById(onlyCast, 'cast_contract');
      expect(cc.kind, 'contract');
      expect(cc.protectedBlock, isFalse);
      expect(cc.decision, BlockDecision.kept);
    });
  });

  group('5. 超预算保护、items/messages 恒等、临时禁用与禁用块', () {
    test('极小预算下 order 50+ 的 main 与 jailbreak 完整保留，lore/memory/contract 让位并记原因', () {
      final List<PresetPromptBlock> blocks = <PresetPromptBlock>[];
      for (int i = 0; i < 52; i += 1) {
        blocks.add(PresetPromptBlock(
          identifier: 'pad_$i',
          name: '填充$i',
          content: '填充内容$i',
          budgetProtected: false,
        ));
      }
      blocks.add(markerOf('chatHistory'));
      blocks.add(const PresetPromptBlock(
        identifier: 'jailbreak',
        name: '越狱',
        content: 'JAILBREAK_PROTECTED_FULL_TEXT',
      ));
      blocks.add(const PresetPromptBlock(
        identifier: 'main',
        name: '主提示',
        content: 'MAIN_PROTECTED_FULL_TEXT_完整主提示',
      ));
      expect(planOf(blocks).promptOrder.indexOf('main'), greaterThan(50));

      final List<LoreEntry> lore = <LoreEntry>[
        for (int i = 0; i < 16; i += 1)
          LoreEntry(
            id: 'bulk_lore_$i',
            worldId: 'w1',
            title: '大词条$i',
            content: 'LORE_BULKY_BODY_$i ${List<String>.filled(200, '冗长世界设定文字。').join()}',
            // Non-constant edge lore is what budget pressure drops first; constant
            // lore is protected under P-05 and covered by dedicated tests.
            constant: false,
            priority: 2,
            position: kLorePosBeforeChar,
          ),
      ];
      final List<MemoryRecord> memories = <MemoryRecord>[
        for (int i = 0; i < 16; i += 1)
          MemoryRecord(
            id: 'bulk_mem_$i',
            storyId: 's1',
            layer: MemoryLayer.immediate,
            content: 'MEM_BULKY_${i}_${List<String>.filled(150, '记忆摘要内容。').join()}',
            createdAt: t0,
          ),
      ];
      final List<Message> transcript = <Message>[
        for (int i = 1; i <= 30; i += 1)
          messageOf(i, 'HIST_BULKY_$i ${List<String>.filled(100, '雨夜历史。').join()}',
              role: i.isOdd ? MessageRole.user : MessageRole.narrator),
      ];

      final Story tight = storyOf(
        maxContextTokens: 800,
        reservedOutputTokens: 0,
        stateWriteMode: StateWriteMode.autoCommit,
        allowModelStateWrites: true,
      );
      final CompiledPrompt p = compiler.compile(reqOf(
        story: tight,
        plan: planOf(blocks),
        lore: lore,
        memories: memories,
        transcript: transcript,
        playerInput: '玩家永不裁输入PLAYER_KEEP',
      ));
      expectItemsMatchMessages(p);

      final String all = p.messages.map((PromptMessage m) => m.content).join('\n');
      expect(all, contains('MAIN_PROTECTED_FULL_TEXT_完整主提示'));
      expect(all, contains('JAILBREAK_PROTECTED_FULL_TEXT'));
      expect(all, contains('玩家永不裁输入PLAYER_KEEP'));
      expect(itemById(p, 'main').decision, BlockDecision.kept);
      expect(itemById(p, 'jailbreak').decision, BlockDecision.kept);

      final List<CompiledPromptItem> droppedLore = p.items
          .where((CompiledPromptItem e) => e.kind == 'lore' && e.decision == BlockDecision.dropped)
          .toList();
      final List<CompiledPromptItem> droppedMem = p.items
          .where(
              (CompiledPromptItem e) => e.kind == 'memory' && e.decision == BlockDecision.dropped)
          .toList();
      expect(droppedLore, isNotEmpty, reason: '大量边缘 lore 应在超预算时被压缩丢弃');
      expect(droppedMem, isNotEmpty, reason: '低优先级记忆应在超预算时被丢弃');
      for (final CompiledPromptItem e in <CompiledPromptItem>[...droppedLore, ...droppedMem]) {
        expect(e.reason, isNotNull);
        expect(e.tokens, 0);
        expect(e.originalTokens, greaterThan(0));
        expect(e.text, isNotEmpty, reason: 'dropped 行保留原始候选文本供展开查看');
      }

      final CompiledPromptItem sc = itemById(p, 'state_contract');
      expect(sc.protectedBlock, isFalse);
      expect(sc.decision != BlockDecision.kept, isTrue,
          reason: '契约非 required 非 protected，预算不足时先压缩或丢弃');

      expect(
        p.trace.entries.any((TraceEntry e) =>
            e.decision == BlockDecision.dropped &&
            (e.reason == 'budget' || (e.reason ?? '').startsWith('category_cap'))),
        isTrue,
      );

      // 临时禁用 jailbreak：不进 messages，items 原位置 dropped + temporarilyDisabled。
      final CompiledPrompt td = compiler.compile(reqOf(
        story: storyOf(maxContextTokens: 50000),
        plan: planOf(blocks),
        disabledPresetBlockIds: const <String>{'jailbreak'},
      ));
      expectItemsMatchMessages(td);
      expect(
          td.messages.any((PromptMessage m) => m.content.contains('JAILBREAK_PROTECTED_FULL_TEXT')),
          isFalse);
      final List<CompiledPromptItem> jbRows =
          td.items.where((CompiledPromptItem e) => e.identifier == 'jailbreak').toList();
      expect(jbRows, hasLength(1));
      final CompiledPromptItem jbRow = jbRows.single;
      expect(jbRow.decision, BlockDecision.dropped);
      expect(jbRow.temporarilyDisabled, isTrue);
      expect(jbRow.reason, 'temporarily_disabled');
      expect(jbRow.tokens, 0);
      expect(jbRow.text, contains('JAILBREAK_PROTECTED_FULL_TEXT'));
      // 在原 prompt_order 位置（chatHistory 后、main 前）显示为 dropped 行。
      final int jbItemIdx =
          td.items.indexWhere((CompiledPromptItem e) => e.identifier == 'jailbreak');
      final int mainItemIdx = td.items.indexWhere((CompiledPromptItem e) => e.identifier == 'main');
      expect(jbItemIdx, lessThan(mainItemIdx));
      expect(
          td.trace.entries.any((TraceEntry e) =>
              e.identifier == 'jailbreak' &&
              e.reason == 'temporarily_disabled' &&
              e.temporarilyDisabled),
          isTrue);

      // 预设 enabled=false 块 reason='disabled'，text 给原始 b.content。
      const String rawDisabledText = '  禁用块原文 WITH_SPACES  ';
      final CompiledPrompt dis = compiler.compile(reqOf(
        plan: planOf(<PresetPromptBlock>[
          const PresetPromptBlock(
            identifier: 'offB',
            name: '关块',
            content: rawDisabledText,
            enabled: false,
          ),
          markerOf('chatHistory'),
        ]),
      ));
      expectItemsMatchMessages(dis);
      final CompiledPromptItem offItem = itemById(dis, 'offB');
      expect(offItem.decision, BlockDecision.dropped);
      expect(offItem.reason, 'disabled');
      expect(offItem.temporarilyDisabled, isFalse);
      expect(offItem.text, rawDisabledText);
    });
  });

  group('6. 缺 marker 提示与默认安全位置', () {
    test('缺 worldInfoBefore 与 chatHistory 时记录 missingMarkers、warnings，内容不丢', () {
      final List<PresetPromptBlock> blocks = <PresetPromptBlock>[
        const PresetPromptBlock(identifier: 'main', name: '主', content: 'MISSING_PLAN_MAIN'),
        markerOf('charDescription'),
        const PresetPromptBlock(
          identifier: 'jailbreak',
          name: '尾后',
          content: 'MISSING_PLAN_JAILBREAK',
        ),
      ];
      final CompiledPrompt p = compiler.compile(reqOf(
        plan: planOf(blocks),
        lore: const <LoreEntry>[
          LoreEntry(
            id: 'bm',
            worldId: 'w1',
            title: '缺marker词条',
            content: 'LORE_BEFORE_MISSING_MARKER_BODY',
            constant: true,
            position: kLorePosBeforeChar,
          ),
        ],
        transcript: <Message>[messageOf(1, 'MISS_H1'), messageOf(2, 'MISS_H2')],
        playerInput: 'MISS_PLAYER_INPUT',
      ));
      expectItemsMatchMessages(p);
      expect(p.missingMarkers, contains('worldInfoBefore'));
      expect(p.missingMarkers, contains('chatHistory'));
      expect(
          p.trace.warnings.any(
              (String w) => w.contains('预设缺少 worldInfoBefore marker') && w.contains('已按默认位置放置')),
          isTrue);
      expect(
          p.trace.warnings
              .any((String w) => w.contains('预设缺少 chatHistory marker') && w.contains('已按默认位置放置')),
          isTrue);

      final int mainIdx = msgIndexOf(p, 'MISSING_PLAN_MAIN');
      final int loreIdx = msgIndexOf(p, 'LORE_BEFORE_MISSING_MARKER_BODY');
      final int h1Idx = msgIndexOf(p, 'MISS_H1');
      final int inputIdx = msgIndexOf(p, 'MISS_PLAYER_INPUT');
      final int jailIdx = msgIndexOf(p, 'MISSING_PLAN_JAILBREAK');
      expect(loreIdx, isNonNegative);
      expect(h1Idx, greaterThan(mainIdx));
      expect(inputIdx, greaterThan(h1Idx));
      expect(jailIdx, greaterThan(inputIdx),
          reason: 'chatHistory 缺失时聊天序列放在内联前缀之后、第一个 jailbreak 之前');
    });
  });

  group('7. Prefill 策略与末尾 assistant 消息', () {
    List<PresetPromptBlock> prefillBlocks() => <PresetPromptBlock>[
          const PresetPromptBlock(
            identifier: 'main',
            name: '主',
            content: 'PREFILL_TEST_MAIN_BODY',
            prefill: 'BLOCK_PREFILL_1',
          ),
          const PresetPromptBlock(
            identifier: 'tail',
            name: '尾',
            content: 'PREFILL_TEST_TAIL_BODY',
            prefill: 'BLOCK_PREFILL_2',
          ),
          markerOf('chatHistory'),
        ];

    test('默认 mapAssistant 且非原生：末尾 assistant prefill、prefillMapped=true、块正文不串 prefill', () {
      final CompiledPrompt p = compiler.compile(reqOf(
        plan: planOf(prefillBlocks(), prefill: 'TOP_PREFILL'),
        providerNativePrefill: false,
      ));
      expectItemsMatchMessages(p);
      expect(p.messages.last.role, 'assistant');
      expect(p.prefillMapped, isTrue);
      expect(p.prefillText, 'BLOCK_PREFILL_1\nBLOCK_PREFILL_2\nTOP_PREFILL');
      expect(p.messages.last.content, p.prefillText);
      expect(p.prefillText, startsWith('BLOCK_PREFILL_1'));
      final CompiledPromptItem preItem = itemById(p, 'prefill');
      expect(preItem.kind, 'prefill');
      expect(preItem.source, 'preset.prefill');
      expect(preItem.label, 'prefill');
      expect(preItem.role, 'assistant');
      expect(preItem.decision, BlockDecision.kept);
      final List<CompiledPromptItem> live = p.items
          .where((CompiledPromptItem e) =>
              e.decision == BlockDecision.kept || e.decision == BlockDecision.trimmed)
          .toList();
      expect(live.last.identifier, 'prefill');
      expect(
          p.messages
              .firstWhere((PromptMessage m) => m.content.contains('PREFILL_TEST_MAIN_BODY'))
              .content,
          isNot(contains('TOP_PREFILL')));
      expect(p.trace.warnings.any((String w) => w.contains('prefill 兼容映射')), isTrue);
      expect(
          p.trace.entries.any((TraceEntry e) =>
              e.source == 'preset.prefill' && (e.note ?? '').contains('prefill_compat_mapped')),
          isTrue);

      // 原生支持接口：prefillMapped=false 但仍以末尾 assistant 发出。
      final CompiledPrompt nativeP = compiler.compile(reqOf(
        plan: planOf(<PresetPromptBlock>[markerOf('chatHistory')], prefill: 'ONLY_TOP'),
        providerNativePrefill: true,
      ));
      expect(nativeP.prefillMapped, isFalse);
      expect(nativeP.messages.last.role, 'assistant');
      expect(nativeP.messages.last.content, 'ONLY_TOP');
      expect(nativeP.trace.warnings.any((String w) => w.contains('prefill 兼容映射')), isFalse);
    });

    test('prefillPolicy off/none/disable 时不追加并记 prefill_policy_off', () {
      for (final String policy in <String>['off', 'none', 'disable']) {
        final CompiledPrompt p = compiler.compile(reqOf(
          story: storyOf(prefillPolicy: policy),
          plan: planOf(prefillBlocks(), prefill: 'TOP_PREFILL'),
        ));
        expectItemsMatchMessages(p);
        expect(p.prefillText, '');
        expect(p.prefillMapped, isFalse);
        expect(p.messages.any((PromptMessage m) => m.content.contains('TOP_PREFILL')), isFalse);
        expect(p.messages.any((PromptMessage m) => m.content.contains('BLOCK_PREFILL_1')), isFalse);
        final CompiledPromptItem item = itemById(p, 'prefill');
        expect(item.decision, BlockDecision.dropped);
        expect(item.reason, 'prefill_policy_off');
        expect(item.tokens, 0);
      }
    });

    test('nativeOnly 仅在原生支持时追加，否则记 prefill_not_supported', () {
      final CompiledPrompt yes = compiler.compile(reqOf(
        story: storyOf(prefillPolicy: 'nativeOnly'),
        plan: planOf(prefillBlocks(), prefill: 'TOP_PREFILL'),
        providerNativePrefill: true,
      ));
      expectItemsMatchMessages(yes);
      expect(yes.messages.last.role, 'assistant');
      expect(yes.messages.last.content, yes.prefillText);
      expect(yes.prefillMapped, isFalse);

      final CompiledPrompt no = compiler.compile(reqOf(
        story: storyOf(prefillPolicy: 'nativeOnly'),
        plan: planOf(prefillBlocks(), prefill: 'TOP_PREFILL'),
        providerNativePrefill: false,
      ));
      expectItemsMatchMessages(no);
      expect(no.messages.last.role, isNot('assistant'));
      expect(no.prefillText, '');
      expect(no.prefillMapped, isFalse);
      expect(itemById(no, 'prefill').decision, BlockDecision.dropped);
      expect(itemById(no, 'prefill').reason, 'prefill_not_supported');

      // 块临时禁用时其 prefill 不纳入汇总。
      final CompiledPrompt blockOff = compiler.compile(reqOf(
        plan: planOf(prefillBlocks()),
        disabledPresetBlockIds: const <String>{'main'},
      ));
      expect(blockOff.prefillText, 'BLOCK_PREFILL_2');
    });
  });

  group('补充：asterEnhanced+presetPlan、marker 禁用、未知 marker、JSON 往返、导演注顺序', () {
    test('asterEnhanced 带 presetPlan：挂载显式非 required 增强块，支持按 identifier 临时禁用，不挂 outlineFree', () {
      final CompiledPrompt p = compiler.compile(reqOf(
        story: storyOf(
          promptMode: PromptMode.asterEnhanced,
          stateWriteMode: StateWriteMode.autoCommit,
          allowModelStateWrites: true,
        ),
        plan: planOf(<PresetPromptBlock>[
          const PresetPromptBlock(identifier: 'main', name: '主', content: 'AST_MAIN'),
          ...fullMarkers(),
          const PresetPromptBlock(identifier: 'jailbreak', name: '越狱', content: 'AST_JB'),
        ]),
        style: const StyleProfile(id: 's', name: '风格', narrativeStyle: 'ASTER_STYLE_NARR'),
        outlineDigest: '真实大纲摘要AST_OUTLINE',
      ));
      expectItemsMatchMessages(p);
      expect(itemById(p, 'main').protectedBlock, isTrue);
      expect(itemById(p, 'jailbreak').protectedBlock, isTrue);
      expect(itemById(p, 'aster_guardrails').protectedBlock, isFalse);
      expect(msgIndexOf(p, '互动小说的叙述引擎'), isNonNegative);
      expect(itemById(p, 'styleGuide').protectedBlock, isFalse);
      expect(itemById(p, 'worldFacts').protectedBlock, isFalse);
      expect(itemById(p, 'stateSnapshot').protectedBlock, isFalse);
      expect(itemById(p, 'outlineDigest').protectedBlock, isFalse);
      expect(msgIndexOf(p, '【无大纲叙事引导】'), -1, reason: '结构化路径不挂 outlineFree 机械文案');
      expect(itemById(p, 'state_contract').protectedBlock, isFalse);

      final CompiledPrompt disabled = compiler.compile(reqOf(
        story: storyOf(promptMode: PromptMode.asterEnhanced),
        plan: planOf(<PresetPromptBlock>[
          const PresetPromptBlock(identifier: 'main', name: '主', content: 'AST_MAIN'),
          markerOf('chatHistory'),
        ]),
        disabledPresetBlockIds: const <String>{'aster_guardrails', 'state_contract'},
      ));
      expect(disabled.messages.any((PromptMessage m) => m.content.contains('互动小说的叙述引擎')), isFalse);
      expect(disabled.messages.any((PromptMessage m) => m.content.contains('```state')), isFalse);
      expect(itemById(disabled, 'aster_guardrails').temporarilyDisabled, isTrue);
      expect(itemById(disabled, 'state_contract').temporarilyDisabled, isTrue);
    });

    test('marker enabled=false 时对应槽内容标 marker_disabled，chatHistory 禁用不影响历史', () {
      final CompiledPrompt p = compiler.compile(reqOf(
        plan: planOf(<PresetPromptBlock>[
          const PresetPromptBlock(identifier: 'main', name: '主', content: 'MD_MAIN'),
          markerOf('charDescription', enabled: false),
          markerOf('chatHistory', enabled: false),
        ]),
        transcript: <Message>[messageOf(1, 'MD_HIST_ONE')],
      ));
      expectItemsMatchMessages(p);
      expect(p.messages.any((PromptMessage m) => m.content.contains('CARD_DESC')), isFalse);
      final CompiledPromptItem cd = itemById(p, 'charDescription');
      expect(cd.decision, BlockDecision.dropped);
      expect(cd.reason, 'marker_disabled');
      expect(msgIndexOf(p, 'MD_HIST_ONE'), isNonNegative, reason: 'chatHistory marker 禁用历史照常');
      expect(msgIndexOf(p, '本轮输入PLAYER_INPUT'), isNonNegative);
    });

    test('未知自定义 marker 不输出占位文本并记 unhandled_marker 与 warning', () {
      final CompiledPrompt p = compiler.compile(reqOf(
        plan: planOf(<PresetPromptBlock>[
          const PresetPromptBlock(identifier: 'main', name: '主', content: 'UM_MAIN'),
          const PresetPromptBlock(
            identifier: 'customMarkerX',
            name: '自定义marker',
            marker: 'customMarkerX',
            isMarker: true,
            content: 'SHOULD_NOT_RENDER_MARKER_CONTENT',
          ),
          markerOf('chatHistory'),
        ]),
      ));
      expectItemsMatchMessages(p);
      expect(msgIndexOf(p, 'SHOULD_NOT_RENDER_MARKER_CONTENT'), -1);
      expect(itemById(p, 'customMarkerX').reason, 'unhandled_marker');
      expect(p.trace.warnings.any((String w) => w.contains('customMarkerX')), isTrue);
    });

    test('导演注在尾块之后、prefill 之前，role system 带【OOC】', () {
      final CompiledPrompt p = compiler.compile(reqOf(
        plan: planOf(<PresetPromptBlock>[
          const PresetPromptBlock(identifier: 'main', name: '主', content: 'DN_MAIN'),
          markerOf('chatHistory'),
          const PresetPromptBlock(identifier: 'jailbreak', name: '越狱', content: 'DN_JAILBREAK'),
        ], prefill: 'DN_PREFILL'),
        directorNote: '导演注内容DIR_NOTE',
      ));
      expectItemsMatchMessages(p);
      final int jbIdx = msgIndexOf(p, 'DN_JAILBREAK');
      final int dirIdx = msgIndexOf(p, '【OOC】导演注内容DIR_NOTE');
      expect(dirIdx, greaterThan(jbIdx));
      expect(p.messages[dirIdx].role, 'system');
      expect(p.messages.last.content, 'DN_PREFILL');
    });

    test('TraceEntry 与 CompiledPromptItem 新字段 JSON 往返；ContextBlock 新增字段不影响 legacy', () {
      const TraceEntry e = TraceEntry(
        section: ContextSection.contract,
        source: 'state.contract',
        decision: BlockDecision.dropped,
        tokens: 0,
        originalTokens: 42,
        reason: 'state_off',
        identifier: 'state_contract',
        role: 'assistant',
        depth: 4,
        protectedBlock: true,
        temporarilyDisabled: true,
      );
      final TraceEntry back = TraceEntry.fromJson(e.toJson());
      expect(back.identifier, 'state_contract');
      expect(back.role, 'assistant');
      expect(back.depth, 4);
      expect(back.protectedBlock, isTrue);
      expect(back.temporarilyDisabled, isTrue);
      expect(back.section, ContextSection.contract);

      const TraceEntry legacy = TraceEntry(
        section: ContextSection.lorebook,
        source: 'lore:a',
        decision: BlockDecision.kept,
        tokens: 10,
      );
      expect(legacy.toJson().containsKey('identifier'), isFalse);
      expect(legacy.toJson().containsKey('protectedBlock'), isFalse);

      const CompiledPromptItem item = CompiledPromptItem(
        identifier: 'x1',
        label: '标签',
        source: 'preset.x1',
        kind: 'preset',
        role: 'user',
        text: '正文',
        tokens: 5,
        originalTokens: 9,
        depth: 2,
        injectionOrder: 7,
        decision: BlockDecision.trimmed,
        reason: 'budget',
        protectedBlock: true,
        temporarilyDisabled: true,
        messageId: 'm1',
        seq: 3,
        name: '名字',
      );
      final CompiledPromptItem ib = CompiledPromptItem.fromJson(item.toJson());
      expect(ib.toMessage().content, '正文');
      expect(ib.toMessage().role, 'user');
      expect(ib.toMessage().name, '名字');
      expect(ib.depth, 2);
      expect(ib.injectionOrder, 7);
      expect(ib.originalTokens, 9);
      expect(ib.decision, BlockDecision.trimmed);
      expect(ib.protectedBlock, isTrue);
      expect(ib.temporarilyDisabled, isTrue);

      final ContextBlock cb = ContextBlock(
        section: ContextSection.lorebook,
        text: 't',
        role: 'assistant',
        injectionOrder: 12,
        protectedBlock: true,
      );
      expect(cb.role, 'assistant');
      expect(cb.injectionOrder, 12);
      expect(cb.protectedBlock, isTrue);
      final ContextBlock legacyCb = ContextBlock(section: ContextSection.lorebook, text: 't');
      expect(legacyCb.role, isNull);
      expect(legacyCb.injectionOrder, 0);
      expect(legacyCb.protectedBlock, isFalse);
    });
  });
}
