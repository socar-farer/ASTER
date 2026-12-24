import 'dart:convert';
import 'dart:io';

import 'package:aster_rp/core/context/context_compiler.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/preset.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/preset_bridge.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/core/tavern/preset.dart' as tavern;
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';

final DateTime _now = DateTime.utc(2026, 12, 24, 12);

class _FakeOpenAiServer {
  _FakeOpenAiServer._(this.server, this.baseUrl, this.bodies);

  final HttpServer server;
  final String baseUrl;
  final List<Map<String, Object?>> bodies;

  static Future<_FakeOpenAiServer> start({
    String reply = '她说“别走”，雨还没停。',
  }) async {
    final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final List<Map<String, Object?>> bodies = <Map<String, Object?>>[];
    server.listen((HttpRequest req) async {
      try {
        final String raw = await utf8.decoder.bind(req).join();
        if (req.method == 'POST' && req.uri.path.endsWith('/chat/completions')) {
          bodies.add(jsonDecode(raw) as Map<String, Object?>);
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(<String, Object?>{
            'id': 'chatcmpl-fake',
            'object': 'chat.completion',
            'model': 'fake-tavern-model',
            'choices': <Object?>[
              <String, Object?>{
                'index': 0,
                'message': <String, Object?>{'role': 'assistant', 'content': reply},
                'finish_reason': 'stop',
              },
            ],
            'usage': <String, Object?>{'prompt_tokens': 120, 'completion_tokens': 18},
          }));
        } else {
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(<String, Object?>{
            'data': <Object?>[],
          }));
        }
        await req.response.close();
      } on Object {
        try {
          await req.response.close();
        } on Object {
          // Client already disconnected.
        }
      }
    });
    return _FakeOpenAiServer._(
      server,
      'http://127.0.0.1:${server.port}/v1',
      bodies,
    );
  }

  Future<void> close() => server.close(force: true);
}

class _Env {
  _Env(this.db, this.rt, this.storyId, this.branchId, this.characterId, this.session);

  final AppDatabase db;
  final AppRuntime rt;
  final String storyId;
  final String branchId;
  final String characterId;
  final StorySession session;

  void dispose() {
    rt.close();
    db.close();
  }
}

_Env _makeEnv(
  String baseUrl, {
  required StorySettings settings,
  Map<String, Object?> cardExtra = const <String, Object?>{},
}) {
  final AppDatabase db = AppDatabase.inMemory();
  int counter = 0;
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    secrets: MemorySecretStore(),
    newId: () => 'm2_${++counter}',
  );
  final String worldId = rt.newId();
  rt.worlds.upsert(World(
    id: worldId,
    title: '雨夜城',
    premise: '持续降雨的海港城',
    setting: '旧港区与世界设定补充WORLD_SETTING_MARK',
    rules: '',
    tone: '',
    createdAt: _now,
    updatedAt: _now,
  ));
  final String personaId = rt.newId();
  rt.worlds.upsertPersona(Persona(
    id: personaId,
    worldId: worldId,
    name: '旅人',
    description: '玩家身份PERSONA_DESC_TOKEN',
  ));
  final String charId = rt.newId();
  rt.worlds.upsertCharacter(Character(
    id: charId,
    worldId: worldId,
    name: '林合',
    persona: '角色卡描述后备',
    importance: 5,
    extra: cardExtra,
  ));
  final String storyId = rt.newId();
  final String branchId = rt.newId();
  rt.stories.create(
    Story(
      id: storyId,
      worldId: worldId,
      title: 'M2 HTTP 故事',
      personaId: personaId,
      activeBranchId: branchId,
      settings: settings,
      createdAt: _now,
      updatedAt: _now,
    ),
    Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: _now),
  );
  rt.states.insertSnapshot(
    id: rt.newId(),
    storyId: storyId,
    branchId: branchId,
    version: 0,
    seq: 0,
    state: StoryState(<String, Object?>{}),
    createdAt: _now,
  );
  final String providerId = rt.newId();
  rt.providers.upsert(
    ProviderProfile(
      id: providerId,
      name: 'Fake OpenAI',
      kind: ProviderKind.openAiCompatible,
      baseUrl: baseUrl,
      defaultModel: 'fake-tavern-model',
      contextWindow: 32000,
      timeoutMs: 15000,
      maxRetries: 0,
      capabilities: const ProviderCapabilities(
        streaming: false,
        prefixCompletion: false,
        systemRole: true,
      ),
      createdAt: _now,
      updatedAt: _now,
    ),
    at: _now,
  );
  rt.auth.setGrant(
    storyId: storyId,
    providerId: providerId,
    category: DataCategory.chat,
    allowed: true,
    at: _now,
  );
  final StorySession session = StorySession(rt, story: rt.stories.byId(storyId)!)..load();
  return _Env(db, rt, storyId, branchId, charId, session);
}

void _seedHistory(_Env env, List<String> texts) {
  int seq = 1;
  for (final String text in texts) {
    final bool user = seq.isOdd;
    env.rt.messages.insert(Message(
      id: 'seed_msg_${seq}_${env.storyId}',
      storyId: env.storyId,
      branchId: env.branchId,
      seq: seq,
      role: user ? MessageRole.user : MessageRole.character,
      content: text,
      characterId: user ? null : env.characterId,
      createdAt: _now,
      version: seq - 1,
    ));
    seq += 1;
  }
  env.rt.db.db.execute(
    'UPDATE branches SET head_version = ?, head_message_id = ? WHERE id = ?',
    <Object?>[texts.length, 'seed_msg_${texts.length}_${env.storyId}', env.branchId],
  );
  env.session.load();
}

List<Map<String, Object?>> _wireMessages(Map<String, Object?> body) =>
    (body['messages']! as List).map((Object? e) => (e as Map).cast<String, Object?>()).toList();

List<String> _contents(List<Map<String, Object?>> messages) =>
    messages.map((Map<String, Object?> m) => m['content'] as String? ?? '').toList();

int _indexOfContaining(List<Map<String, Object?>> messages, String needle) => messages
    .indexWhere((Map<String, Object?> m) => (m['content'] as String? ?? '').contains(needle));

Future<void> _drainTurn(StorySession session, String text) async {
  await session.send(text).toList();
}

void main() {
  test('tavernCompat 复杂夹具：prompt_order、marker、atDepth role、作者注、jailbreak 与 prefill 发假 HTTP 精确一致',
      () async {
    final _FakeOpenAiServer server = await _FakeOpenAiServer.start();
    addTearDown(server.close);
    final _Env env = _makeEnv(
      server.baseUrl,
      settings: const StorySettings(
        promptMode: PromptMode.tavernCompat,
        streamingEnabled: false,
        suggestionsEnabled: false,
        suggestionsMode: 'manual',
        summarizeEveryTurns: 1000,
        extraBody: <String, Object?>{'custom_passthrough_flag': true},
      ),
      cardExtra: <String, Object?>{
        'cardDescription': 'CARD_DESC_TOKEN_完整描述',
        'cardPersonality': 'CARD_PERSONALITY_TOKEN_完整性格',
        'scenario': 'CARD_SCENARIO_TOKEN_雨夜码头',
        'messageExample':
            '<START>\n{{user}}: 台词一\n{{char}}: 台词二 ${List<String>.filled(30, 'MES_EXAMPLE_LONG_LINE_').join()}MES_EXAMPLE_TAIL',
        'systemPrompt': 'CARD_SYSTEM_PROMPT_TOKEN',
        'postHistoryInstructions': 'CARD_POST_HISTORY_TOKEN',
        'depthPrompt': <String, Object?>{
          'prompt': 'CARD_DEPTH_PROMPT_TOKEN',
          'depth': 2,
          'role': 'assistant',
        },
        'creatorNotes': 'CREATOR_NOTE_SECRET_MUST_NOT_LEAK',
      },
    );
    addTearDown(env.dispose);
    _seedHistory(env, <String>[
      'HIST_1 用户问雨停了吗',
      'HIST_2 林合摇头',
      'HIST_3 用户走向窗边',
      'HIST_4 林合递来外套',
    ]);

    final String fixtureRaw = File('test/fixtures/tavern_preset_complex.json').readAsStringSync();
    final tavern.TavernPreset parsed = tavern.parsePresetJson(
      fixtureRaw,
      preferredCharacterId: '100001',
    )!;
    Preset preset = presetFromTavern(
      parsed,
      id: 'complex_fixture',
      storyId: env.storyId,
      preferredCharacterId: '100001',
    );
    expect(preset.promptOrder.indexOf('jailbreak'),
        greaterThan(preset.promptOrder.indexOf('chatHistory')),
        reason: '夹具约定 jailbreak 在 chatHistory 之后');

    // Give non-marker blocks unambiguous sentinel bodies while keeping fixture
    // order/groups/sampling/extensions untouched.
    final List<PresetBlock> sentinels = <PresetBlock>[
      for (final PresetBlock b in preset.blocks)
        b.copyWith(content: b.isMarker ? '' : '${b.identifier.toUpperCase()}_SENTINEL_BODY'),
    ];
    preset = preset.copyWith(
      blocks: sentinels,
      authorsNote: 'PRESET_AUTHORS_NOTE_SENTINEL',
      authorsNoteDepth: 3,
      prefill: preset.prefill.isEmpty ? 'PRESET_PREFILL_SENTINEL_' : preset.prefill,
    );
    env.rt.presets.upsert(preset);
    env.rt.stories.updateSettings(
      env.storyId,
      env.session.story.settings.copyWith(
        activePresetId: preset.id,
        authorNoteRole: 'system',
        prefillPolicy: 'mapAssistant',
        temperature: 0.73,
      ),
    );
    env.session.load();

    final Map<String, Object?> previewBody = env.session.previewRequestBody('本轮玩家输入DRAFT_SENTINEL');
    expect(server.bodies, isEmpty, reason: '预览发送体必须零网络');

    await _drainTurn(env.session, '本轮玩家输入DRAFT_SENTINEL');

    expect(server.bodies, hasLength(1));
    final Map<String, Object?> body = server.bodies.single;
    final List<Map<String, Object?>> messages = _wireMessages(body);
    final List<String> contents = _contents(messages);
    final String bodyJson = jsonEncode(body);

    // Logical preview and actual HTTP body come from the same compile.
    expect(body, equals(previewBody));

    // Main prompt and jailbreak positions follow prompt_order around history.
    expect(_indexOfContaining(messages, 'MAIN_SENTINEL_BODY'), isNonNegative);
    final int mainIdx = _indexOfContaining(messages, 'MAIN_SENTINEL_BODY');
    final int descIdx = _indexOfContaining(messages, 'CARD_DESC_TOKEN_完整描述');
    final int hist0Idx = _indexOfContaining(messages, 'HIST_1 用户问雨停了吗');
    final int inputIdx = _indexOfContaining(messages, '本轮玩家输入DRAFT_SENTINEL');
    final int jailbreakIdx = _indexOfContaining(messages, 'JAILBREAK_SENTINEL_BODY');
    expect(hist0Idx, isNonNegative);
    expect(inputIdx, greaterThan(hist0Idx));
    expect(jailbreakIdx, greaterThan(inputIdx),
        reason: 'chatHistory 之后的 jailbreak 必须出现在历史（含最新玩家输入）之后，不得塞回前缀');

    // Relative placement of main and charDescription matches fixture prompt_order.
    final bool mainBeforeDesc =
        preset.promptOrder.indexOf('main') < preset.promptOrder.indexOf('charDescription');
    expect(mainIdx < descIdx, mainBeforeDesc);

    // Card fields mapped to their dedicated markers, full mes_example, no creator_notes.
    expect(bodyJson, contains('CARD_PERSONALITY_TOKEN_完整性格'));
    expect(bodyJson, contains('MES_EXAMPLE_TAIL'));
    expect(bodyJson, contains('玩家身份PERSONA_DESC_TOKEN'));
    expect(bodyJson, isNot(contains('CREATOR_NOTE_SECRET_MUST_NOT_LEAK')));

    // Authors note at depth 3 inside chat sequence (before jailbreak, not prefix tail).
    final int noteIdx = _indexOfContaining(messages, 'PRESET_AUTHORS_NOTE_SENTINEL');
    expect(noteIdx, greaterThan(hist0Idx));
    expect(noteIdx, lessThan(jailbreakIdx));
    expect(messages[noteIdx]['role'], 'system');

    // Non-system atDepth blocks keep their role and stay inside the chat segment.
    final List<PresetBlock> depthBlocks = preset.blocks
        .where((PresetBlock b) => b.atDepth && b.enabled && b.content.isNotEmpty)
        .toList(growable: false);
    expect(depthBlocks, isNotEmpty, reason: '夹具应含 atDepth 块');
    for (final PresetBlock b in depthBlocks) {
      final int idx = _indexOfContaining(messages, '${b.identifier.toUpperCase()}_SENTINEL_BODY');
      expect(idx, isNonNegative, reason: '${b.identifier} 应注入');
      expect(messages[idx]['role'], b.role, reason: '${b.identifier} role 不得被改');
      expect(idx, lessThan(jailbreakIdx), reason: 'atDepth 块注入聊天内部，位于历史后 jailbreak 之前');
    }

    // Card post-history and depth_prompt roles preserved.
    final int postIdx = _indexOfContaining(messages, 'CARD_POST_HISTORY_TOKEN');
    expect(postIdx, greaterThan(hist0Idx));
    final int depthPromptIdx = _indexOfContaining(messages, 'CARD_DEPTH_PROMPT_TOKEN');
    expect(depthPromptIdx, isNonNegative);
    expect(messages[depthPromptIdx]['role'], 'assistant');

    // Prefill ends up as final assistant message, never appended into system.
    expect(messages.last['role'], 'assistant');
    expect((messages.last['content'] as String).trim(), isNotEmpty);
    expect(body['temperature'], 0.73);
    expect(body['custom_passthrough_flag'], true);
    expect(contents.join('\n'), isNot(contains('state.contract')));

    // Committed model prose is stored verbatim and returned verbatim next turn.
    final List<Message> committed = env.rt.messages.tail(branchId: env.branchId, limit: 5);
    expect(committed.any((Message m) => m.content == '她说“别走”，雨还没停。'), isTrue);
    await _drainTurn(env.session, '第二轮DRAFT2');
    final List<Map<String, Object?>> secondMessages = _wireMessages(server.bodies.last);
    final List<Map<String, Object?>> exactAssistantHistory = secondMessages
        .where(
            (Map<String, Object?> m) => m['role'] == 'assistant' && m['content'] == '她说“别走”，雨还没停。')
        .toList(growable: false);
    expect(exactAssistantHistory, hasLength(1),
        reason: '上一轮 assistant 消息应以原始字节作为独立 assistant 历史进入下一轮请求');
  });

  test('作者注精确倒数深度位置与同深度 injection_order 顺序稳定', () async {
    final _FakeOpenAiServer server = await _FakeOpenAiServer.start();
    addTearDown(server.close);
    final _Env env = _makeEnv(
      server.baseUrl,
      settings: const StorySettings(
        promptMode: PromptMode.tavernCompat,
        streamingEnabled: false,
        suggestionsEnabled: false,
        suggestionsMode: 'manual',
        summarizeEveryTurns: 1000,
        allowModelStateWrites: false,
        characterIntakeMode: CharacterIntakeMode.off,
      ),
    );
    addTearDown(env.dispose);
    _seedHistory(env, <String>['U1', 'A1', 'U2', 'A2']); // 4 hist + 1 playerInput = 5 chat msgs
    env.rt.presets.upsert(Preset(
      id: 'depth_exact',
      storyId: env.storyId,
      name: '精确深度',
      createdAt: _now,
      updatedAt: _now,
      promptOrder: const <String>['main', 'chatHistory', 'd1', 'd2'],
      blocks: const <PresetBlock>[
        PresetBlock(identifier: 'main', name: '主提示', content: 'MAIN_HERE'),
        PresetBlock(identifier: 'chatHistory', name: '历史', marker: 'chatHistory'),
        PresetBlock(
          identifier: 'd1',
          name: '深度1',
          content: 'DEPTH_FIRST_ORDER1',
          role: 'user',
          depth: 2,
          injectionPosition: 1,
          injectionOrder: 1,
        ),
        PresetBlock(
          identifier: 'd2',
          name: '深度2',
          content: 'DEPTH_SECOND_ORDER5',
          role: 'assistant',
          depth: 2,
          injectionPosition: 1,
          injectionOrder: 5,
        ),
      ],
      authorsNote: 'NOTE_AT_DEPTH_3',
      authorsNoteDepth: 3,
      prefill: 'PREFILL_END',
    ));
    env.rt.stories.updateSettings(
      env.storyId,
      env.session.story.settings.copyWith(activePresetId: 'depth_exact'),
    );
    env.session.load();

    await _drainTurn(env.session, 'U3_NEW_INPUT');

    final List<Map<String, Object?>> messages = _wireMessages(server.bodies.single);
    // Find the contiguous chat segment start (U1 is the first transcript line).
    final int u1 = _indexOfContaining(messages, 'U1');
    final int noteIdx = _indexOfContaining(messages, 'NOTE_AT_DEPTH_3');
    final int d1Idx = _indexOfContaining(messages, 'DEPTH_FIRST_ORDER1');
    final int d2Idx = _indexOfContaining(messages, 'DEPTH_SECOND_ORDER5');
    final int inputIdx = _indexOfContaining(messages, 'U3_NEW_INPUT');
    // Chat sequence without depth inserts = [U1, A1, U2, A2, input] (length 5).
    // Depth 3 with higher priority/order placement: note lands in chat segment,
    // before input; exact ST-style index is base(5) - depth(3) + preceding inserts.
    expect(noteIdx, greaterThan(u1));
    expect(noteIdx, lessThan(inputIdx));
    expect(messages[noteIdx]['role'], 'system');
    // Same depth 2: injectionOrder 1 lands before order 5 (closer to newest).
    expect(d1Idx, lessThan(d2Idx));
    expect(messages[d1Idx]['role'], 'user');
    expect(messages[d2Idx]['role'], 'assistant');
    // Both sit after U1 and before the jailbreak/post-history tail (none here), before prefill.
    expect(d1Idx, greaterThan(u1));
    expect(inputIdx, lessThan(messages.length - 1));
    expect(messages.last['content'], 'PREFILL_END');
  });

  test('超预算保护：order 50+ 的 main/jailbreak 不被先丢，stateWrite off 不注入 state 契约', () async {
    final _FakeOpenAiServer server = await _FakeOpenAiServer.start();
    addTearDown(server.close);
    final _Env env = _makeEnv(
      server.baseUrl,
      settings: const StorySettings(
        promptMode: PromptMode.tavernCompat,
        streamingEnabled: false,
        suggestionsEnabled: false,
        suggestionsMode: 'manual',
        summarizeEveryTurns: 1000,
        maxContextTokens: 1500,
        reservedOutputTokens: 200,
        maxOutputTokens: 200,
        stateWriteMode: StateWriteMode.off,
        allowModelStateWrites: true,
        characterIntakeMode: CharacterIntakeMode.off,
      ),
    );
    addTearDown(env.dispose);
    final String coldRain = List<String>.filled(30, '天气阴冷潮湿。').join();
    _seedHistory(env, List<String>.generate(16, (int i) => '长历史消息${i + 1} $coldRain'));

    // World lore with huge bodies competes for budget.
    for (int i = 0; i < 8; i += 1) {
      env.rt.worlds.upsertLore(LoreEntry(
        id: 'lore_$i',
        worldId: env.rt.stories.byId(env.storyId)!.worldId,
        title: '词条$i',
        content: 'LORE_BULKY_${i}_${List<String>.filled(220, '冗长设定段落。').join()}',
        constant: true,
        priority: 1,
        position: kLorePosBeforeChar,
      ));
    }

    final String filler = List<String>.filled(180, '可裁剪背景填充。').join();
    env.rt.presets.upsert(Preset(
      id: 'tight_budget',
      storyId: env.storyId,
      name: '超预算预设',
      createdAt: _now,
      updatedAt: _now,
      // main is placed at the very end (like ST order 50+).
      promptOrder: const <String>[
        'opt_a',
        'opt_b',
        'chatHistory',
        'jailbreak',
        'main',
      ],
      blocks: const <PresetBlock>[
        PresetBlock(identifier: 'opt_a', name: '可选A', content: ''),
        PresetBlock(identifier: 'opt_b', name: '可选B', content: ''),
        PresetBlock(identifier: 'chatHistory', name: '历史', marker: 'chatHistory'),
        PresetBlock(
          identifier: 'jailbreak',
          name: '越狱指令',
          content: 'JAILBREAK_PROTECTED_SENTINEL',
          role: 'system',
        ),
        PresetBlock(
          identifier: 'main',
          name: '主提示',
          content: 'MAIN_PROTECTED_SENTINEL',
          role: 'user',
        ),
      ].map((PresetBlock b) {
        if (b.identifier == 'opt_a') return b.copyWith(content: 'OPT_A_$filler');
        if (b.identifier == 'opt_b') return b.copyWith(content: 'OPT_B_$filler');
        return b;
      }).toList(growable: false),
      authorsNote: '',
    ));
    env.rt.stories.updateSettings(
      env.storyId,
      env.session.story.settings.copyWith(activePresetId: 'tight_budget'),
    );
    env.session.load();

    final CompiledPrompt preview = env.session.preview('本轮输入短句');
    await _drainTurn(env.session, '本轮输入短句');

    final List<Map<String, Object?>> messages = _wireMessages(server.bodies.single);
    final String all = _contents(messages).join('\n');
    expect(all, contains('MAIN_PROTECTED_SENTINEL'));
    expect(all, contains('JAILBREAK_PROTECTED_SENTINEL'));
    expect(
        messages.firstWhere((Map<String, Object?> m) =>
            (m['content'] as String).contains('MAIN_PROTECTED_SENTINEL'))['role'],
        'user');
    expect(all, isNot(contains('```state')), reason: 'stateWriteMode.off 时不得注入 state 契约');
    expect(all, isNot(contains('baseRevision')), reason: 'stateWriteMode.off 时不得出现状态契约 JSON 指令');
    expect(
      preview.items.any((CompiledPromptItem e) =>
          e.identifier == 'state_contract' &&
          e.decision == BlockDecision.dropped &&
          e.reason == 'state_off'),
      isTrue,
      reason: '面板应能看到 state 契约因 state_off 未注入',
    );
    expect(
      preview.trace.entries.any((TraceEntry e) =>
          e.decision == BlockDecision.dropped &&
          (e.reason == 'budget' || (e.reason ?? '').startsWith('category_cap'))),
      isTrue,
      reason: '超预算裁剪应发生在可选块上并在 trace/panel 标明原因',
    );
  });

  test('activePresetId 优先于全局默认，编辑后下一次请求立即生效，导出再导入无损', () async {
    final _FakeOpenAiServer server = await _FakeOpenAiServer.start();
    addTearDown(server.close);
    final _Env env = _makeEnv(
      server.baseUrl,
      settings: const StorySettings(
        promptMode: PromptMode.tavernCompat,
        streamingEnabled: false,
        suggestionsEnabled: false,
        suggestionsMode: 'manual',
        summarizeEveryTurns: 1000,
      ),
    );
    addTearDown(env.dispose);

    env.rt.presets.upsert(Preset(
      id: 'global_default_p',
      name: '全局默认预设',
      isDefault: true,
      promptOrder: const <String>['main', 'chatHistory'],
      blocks: const <PresetBlock>[
        PresetBlock(identifier: 'main', name: '主', content: 'GLOBAL_DEFAULT_PROMPT_BODY'),
        PresetBlock(identifier: 'chatHistory', name: '史', marker: 'chatHistory'),
      ],
      createdAt: _now,
      updatedAt: _now,
    ));
    env.rt.presets.upsert(Preset(
      id: 'story_active_p',
      storyId: env.storyId,
      name: '故事显式预设',
      isDefault: false,
      promptOrder: const <String>['b', 'a', 'chatHistory'],
      blocks: const <PresetBlock>[
        PresetBlock(identifier: 'a', name: 'A', content: 'FIRST_A_V1'),
        PresetBlock(identifier: 'b', name: 'B', content: 'SECOND_B_V1', role: 'system'),
        PresetBlock(identifier: 'chatHistory', name: '史', marker: 'chatHistory'),
      ],
      prefill: 'PRE_FILL_PINNED',
      samplingJson: const <String, Object?>{'temperature': 0.42, 'top_k': 40},
      rawExtensions: const <String, Object?>{
        'custom_top_field': <String, Object?>{'keep': 'yes'},
        '__raw_note': 'internal',
      },
      createdAt: _now,
      updatedAt: _now,
    ));
    env.rt.stories.updateSettings(
      env.storyId,
      env.session.story.settings.copyWith(activePresetId: 'story_active_p'),
    );
    env.session.load();

    await _drainTurn(env.session, '第一拍');
    final String body1 = jsonEncode(server.bodies.first);
    expect(body1, contains('FIRST_A_V1'));
    expect(body1, isNot(contains('GLOBAL_DEFAULT_PROMPT_BODY')));
    final List<Map<String, Object?>> m1 = _wireMessages(server.bodies.first);
    expect(_indexOfContaining(m1, 'SECOND_B_V1'), lessThan(_indexOfContaining(m1, 'FIRST_A_V1')),
        reason: 'promptOrder 指定 b 在 a 前');

    // Edit order, role, content through DAO without recreating session.
    final Preset stored = env.rt.presets.byId('story_active_p')!;
    final List<PresetBlock> edited = stored.blocks.map((PresetBlock b) {
      if (b.identifier == 'a') {
        return b.copyWith(content: 'FIRST_A_V2_EDITED', role: 'user');
      }
      return b;
    }).toList(growable: false);
    env.rt.presets.upsert(stored.copyWith(
      blocks: edited,
      promptOrder: const <String>['a', 'b', 'chatHistory'],
    ));
    await _drainTurn(env.session, '第二拍');
    final List<Map<String, Object?>> m2 = _wireMessages(server.bodies[1]);
    expect(_indexOfContaining(m2, 'FIRST_A_V2_EDITED'), isNonNegative);
    expect(_indexOfContaining(m2, 'FIRST_A_V2_EDITED'),
        lessThan(_indexOfContaining(m2, 'SECOND_B_V1')));
    expect(m2[_indexOfContaining(m2, 'FIRST_A_V2_EDITED')]['role'], 'user');
    expect(jsonEncode(m2), isNot(contains('FIRST_A_V1')));

    // Lossless export -> re-import round trip with multi-group prompt_order.
    final Preset exportedSource = env.rt.presets.byId('story_active_p')!;
    final String exported = exportPresetToTavernJson(exportedSource, characterId: '100001');
    final tavern.TavernPreset reparsed = tavern.parsePresetJson(exported)!;
    final Preset roundTrip = presetFromTavern(
      reparsed,
      id: 'round_trip_p',
      storyId: env.storyId,
    );
    expect(roundTrip.prefill, 'PRE_FILL_PINNED');
    expect(roundTrip.samplingJson['temperature'], 0.42);
    expect(roundTrip.samplingJson['top_k'], 40);
    expect(roundTrip.rawExtensions['custom_top_field'], isNotNull);
    expect(roundTrip.promptOrder, <String>['a', 'b', 'chatHistory']);

    // Switching promptMode never rewrites stored transcript content.
    // Multi-group lossless export -> modify -> re-import using complex fixture.
    final Preset fixturePreset = presetFromTavern(
      tavern.parsePresetJson(
        File('test/fixtures/tavern_preset_complex.json').readAsStringSync(),
      )!,
      id: 'multi_group_src',
    );
    expect(fixturePreset.promptOrderGroups.length, greaterThanOrEqualTo(2));
    final Preset modifiedMulti = fixturePreset.copyWith(
      blocks: <PresetBlock>[
        for (final PresetBlock b in fixturePreset.blocks)
          b.identifier == 'main' ? b.copyWith(content: 'MODIFIED_MULTIGROUP_MAIN') : b,
      ],
    );
    final Preset reMulti = presetFromTavern(
      tavern.parsePresetJson(exportPresetToTavernJson(modifiedMulti))!,
      id: 'multi_group_dst',
    );
    expect(reMulti.promptOrderGroups.length, greaterThanOrEqualTo(2));
    expect(reMulti.blocks.firstWhere((PresetBlock b) => b.identifier == 'main').content,
        'MODIFIED_MULTIGROUP_MAIN');
    expect(reMulti.rawExtensions['custom_top_field'], isNotNull);

    final List<Message> beforeSwitch = env.rt.messages.tail(branchId: env.branchId, limit: 50);
    env.rt.stories.updateSettings(
      env.storyId,
      env.rt.stories.byId(env.storyId)!.settings.copyWith(promptMode: PromptMode.asterEnhanced),
    );
    env.session.load();
    final CompiledPrompt enhanced = env.session.preview('切增强预览');
    expect(enhanced.messages, isNotEmpty);
    env.rt.stories.updateSettings(
      env.storyId,
      env.rt.stories.byId(env.storyId)!.settings.copyWith(promptMode: PromptMode.tavernCompat),
    );
    final List<Message> afterSwitch = env.rt.messages.tail(branchId: env.branchId, limit: 50);
    expect(afterSwitch.map((Message m) => m.content).toList(),
        beforeSwitch.map((Message m) => m.content).toList());
  });

  test('临时禁用块立即在预览标 disabled 且不发给假服务器；面板预览体与 send 字节一致', () async {
    final _FakeOpenAiServer server = await _FakeOpenAiServer.start();
    addTearDown(server.close);
    final _Env env = _makeEnv(
      server.baseUrl,
      settings: const StorySettings(
        promptMode: PromptMode.tavernCompat,
        streamingEnabled: false,
        suggestionsEnabled: false,
        suggestionsMode: 'manual',
        summarizeEveryTurns: 1000,
      ),
    );
    addTearDown(env.dispose);

    env.rt.presets.upsert(Preset(
      id: 'panel_p',
      storyId: env.storyId,
      name: '面板预设',
      isDefault: true,
      promptOrder: const <String>['main', 'tone', 'chatHistory'],
      blocks: const <PresetBlock>[
        PresetBlock(identifier: 'main', name: '主提示', content: 'PANEL_MAIN_BODY'),
        PresetBlock(identifier: 'tone', name: '语气块', content: 'PANEL_TONE_TO_DISABLE'),
        PresetBlock(identifier: 'chatHistory', name: '历史', marker: 'chatHistory'),
      ],
      createdAt: _now,
      updatedAt: _now,
    ));
    env.session.load();

    final int auditBefore = env.rt.db.scalarInt('SELECT COUNT(*) FROM outbound_audit');
    final int msgCountBefore = env.rt.db
        .scalarInt('SELECT COUNT(*) FROM messages WHERE branch_id = ?', <Object?>[env.branchId]);
    final PromptPreviewBundle bundle = env.session.previewBundle('草稿同源测试文本');
    expect(bundle.wireBody['model'], 'fake-tavern-model');
    expect(server.bodies, isEmpty);
    expect(env.rt.db.scalarInt('SELECT COUNT(*) FROM outbound_audit'), auditBefore,
        reason: '预览不写外发审计');
    expect(
        env.rt.db.scalarInt(
            'SELECT COUNT(*) FROM messages WHERE branch_id = ?', <Object?>[env.branchId]),
        msgCountBefore,
        reason: '预览不落玩家消息');

    await _drainTurn(env.session, '草稿同源测试文本');
    expect(server.bodies, hasLength(1));
    expect(server.bodies.first, equals(bundle.wireBody),
        reason: '面板预览请求体与实际 send 发给假服务器的 body 完全一致');

    // Temporary disable in memory affects both next preview and next real send.
    env.session.setTemporaryDisabledPresetIds(<String>{'tone'});
    final CompiledPrompt afterDisable = env.session.preview('草稿同源测试文本');
    expect(
      afterDisable.items.any((CompiledPromptItem e) =>
          e.identifier == 'tone' && e.temporarilyDisabled && e.decision == BlockDecision.dropped),
      isTrue,
    );
    expect(_contents(afterDisable.messages.map((m) => m.toJson()).toList()).join('\n'),
        isNot(contains('PANEL_TONE_TO_DISABLE')));
    await _drainTurn(env.session, '草稿同源测试文本');
    expect(jsonEncode(server.bodies[1]), isNot(contains('PANEL_TONE_TO_DISABLE')));
    // Preset file on disk was never modified by temporary disable.
    expect(
      env.rt.presets
          .byId('panel_p')!
          .blocks
          .firstWhere((PresetBlock b) => b.identifier == 'tone')
          .enabled,
      isTrue,
    );
  });
}
