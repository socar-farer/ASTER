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
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/core/tavern/character_card.dart';
import 'package:aster_rp/core/text/regex_pipeline.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';

final DateTime _now = DateTime.utc(2026, 12, 24, 14);

class _Server {
  _Server._(this.server, this.baseUrl, this.bodies, this.failNext);

  final HttpServer server;
  final String baseUrl;
  final List<Map<String, Object?>> bodies;
  final List<bool> failNext;

  static Future<_Server> start({String reply = '她说“别走”，雨还没停。'}) async {
    final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final List<Map<String, Object?>> bodies = <Map<String, Object?>>[];
    final List<bool> failNext = <bool>[];
    server.listen((HttpRequest req) async {
      try {
        final String raw = await utf8.decoder.bind(req).join();
        final Map<String, Object?> body =
            raw.isEmpty ? <String, Object?>{} : jsonDecode(raw) as Map<String, Object?>;
        bodies.add(body);
        if (failNext.isNotEmpty && failNext.removeAt(0)) {
          req.response.statusCode = 500;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(<String, Object?>{
            'error': <String, Object?>{'message': 'forced failure for cancel/rollback test'},
          }));
          await req.response.close();
          return;
        }
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(<String, Object?>{
          'id': 'fake-m3',
          'object': 'chat.completion',
          'choices': <Object?>[
            <String, Object?>{
              'index': 0,
              'message': <String, Object?>{'role': 'assistant', 'content': reply},
              'finish_reason': 'stop',
            },
          ],
          'usage': <String, Object?>{'prompt_tokens': 100, 'completion_tokens': 20},
        }));
        await req.response.close();
      } on Object {
        try {
          await req.response.close();
        } on Object {
          // Socket closed.
        }
      }
    });
    return _Server._(server, 'http://127.0.0.1:${server.port}/v1', bodies, failNext);
  }

  Future<void> close() => server.close(force: true);
}

class _Env {
  _Env(this.db, this.rt, this.storyId, this.branchId, this.charId, this.session);

  final AppDatabase db;
  final AppRuntime rt;
  final String storyId;
  final String branchId;
  final String charId;
  final StorySession session;

  void close() {
    rt.close();
    db.close();
  }
}

_Env _env(
  String baseUrl, {
  StorySettings settings = const StorySettings(
    promptMode: PromptMode.tavernCompat,
    streamingEnabled: false,
    suggestionsEnabled: false,
    suggestionsMode: 'manual',
    summarizeEveryTurns: 1000,
  ),
  String personaDesc = '干净玩家Persona描述_PERSONA_CLEAN',
}) {
  final AppDatabase db = AppDatabase.inMemory();
  int n = 0;
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    secrets: MemorySecretStore(),
    newId: () => 'm3_${++n}',
  );
  rt.worlds.upsert(World(
    id: 'w1',
    title: '海港城',
    premise: '',
    setting: '',
    rules: '',
    tone: '',
    createdAt: _now,
    updatedAt: _now,
  ));
  rt.worlds
      .upsertPersona(Persona(id: 'persona1', worldId: 'w1', name: '旅人', description: personaDesc));
  rt.worlds.upsertCharacter(Character(
    id: 'char1',
    worldId: 'w1',
    name: '林合',
    importance: 5,
  ));
  rt.stories.create(
    Story(
      id: 'story1',
      worldId: 'w1',
      title: 'M3 HTTP',
      personaId: 'persona1',
      activeBranchId: 'branch1',
      settings: settings,
      createdAt: _now,
      updatedAt: _now,
    ),
    Branch(id: 'branch1', storyId: 'story1', name: '主线', isMain: true, createdAt: _now),
  );
  rt.states.insertSnapshot(
    id: 'snap0',
    storyId: 'story1',
    branchId: 'branch1',
    version: 0,
    seq: 0,
    state: StoryState(<String, Object?>{}),
    createdAt: _now,
  );
  rt.providers.upsert(ProviderProfile(
    id: 'prov1',
    name: 'M3 Fake',
    kind: ProviderKind.openAiCompatible,
    baseUrl: baseUrl,
    defaultModel: 'm3-model',
    contextWindow: 16000,
    maxRetries: 0,
    timeoutMs: 15000,
    capabilities: const ProviderCapabilities(streaming: false),
    createdAt: _now,
    updatedAt: _now,
  ));
  rt.auth.setGrant(
      storyId: 'story1', providerId: 'prov1', category: DataCategory.chat, allowed: true, at: _now);
  final StorySession s = StorySession(rt, story: rt.stories.byId('story1')!)..load();
  return _Env(db, rt, 'story1', 'branch1', 'char1', s);
}

void _seed(_Env env, List<String> contents) {
  for (int i = 0; i < contents.length; i += 1) {
    final int seq = i + 1;
    final bool user = seq.isOdd;
    env.rt.messages.insert(Message(
      id: 'seed_${env.branchId}_$seq',
      storyId: env.storyId,
      branchId: env.branchId,
      seq: seq,
      role: user ? MessageRole.user : MessageRole.character,
      characterId: user ? null : env.charId,
      content: contents[i],
      createdAt: _now,
      version: seq - 1,
    ));
  }
  env.rt.db.db.execute('UPDATE branches SET head_version = ? WHERE id = ?',
      <Object?>[contents.length, env.branchId]);
  env.session.load();
}

List<Map<String, Object?>> _msgs(Map<String, Object?> body) =>
    (body['messages']! as List).map((Object? e) => (e as Map).cast<String, Object?>()).toList();

String _allText(Map<String, Object?> body) =>
    _msgs(body).map((Map<String, Object?> m) => m['content']).join('\n');

void _upsertPreset(_Env env, String mainContent, {String id = 'var_p'}) {
  env.rt.presets.upsert(Preset(
    id: id,
    storyId: env.storyId,
    name: '变量预设',
    isDefault: true,
    promptOrder: const <String>['main', 'chatHistory'],
    blocks: <PresetBlock>[
      PresetBlock(identifier: 'main', name: '主提示', content: mainContent),
      const PresetBlock(identifier: 'chatHistory', name: '历史', marker: 'chatHistory'),
    ],
    createdAt: _now,
    updatedAt: _now,
  ));
  env.rt.stories.updateSettings(
    env.storyId,
    env.session.story.settings.copyWith(activePresetId: id),
  );
  env.session.load();
}

void main() {
  test('P-03 宏 setvar/settempvar：预览两次不落库、提交一次落库、失败不落库、Undo/Swipe/Fork 回滚隔离', () async {
    final _Server server = await _Server.start();
    addTearDown(server.close);
    final _Env env = _env(server.baseUrl);
    addTearDown(env.close);

    _upsertPreset(
      env,
      '扮演规则正文{{setvar::mood::calm}}{{settempvar::turn_temp::7}}。结尾不要替玩家决定。',
    );

    final String originalBranchId = env.branchId;
    final Map<String, Object?> beforeVars = env.rt.progress.variables(env.branchId);
    expect(beforeVars, isEmpty);

    // Two previews leave DB variables untouched and agree with each other.
    final Map<String, Object?> p1 = env.session.previewRequestBody('第一拍输入');
    final Map<String, Object?> p2 = env.session.previewRequestBody('第一拍输入');
    expect(env.session.lastMacroSnapshot, isNotNull);
    expect(env.rt.progress.variables(env.branchId), isEmpty,
        reason: '预览 setvar 只做内存演算绝不写 branch_variables');
    expect(p1, equals(p2));
    expect(env.session.lastMacroSnapshot!.persistentMutations.map((m) => m.name), contains('mood'));

    await env.session.send('第一拍输入').toList();
    expect(server.bodies, hasLength(1));
    expect(env.rt.progress.variables(env.branchId)['mood'], 'calm', reason: '回合提交后持久 setvar 落库一次');
    expect(env.rt.progress.variables(env.branchId).containsKey('turn_temp'), isFalse,
        reason: 'settempvar 绝不写入分支持久变量表');
    expect(server.bodies.first['messages'], (p1)['messages'], reason: '预览与发送逻辑消息序列逐字节一致');

    // Turn 2 changes mood to tense.
    _upsertPreset(env, '规则二{{setvar::mood::tense}}正文。');
    await env.session.send('第二拍输入').toList();
    expect(env.rt.progress.variables(env.branchId)['mood'], 'tense');

    // Failed generation (HTTP 500) must NOT commit setvar side effects.
    _upsertPreset(env, '规则三{{setvar::mood::broken}}{{setvar::dirty_var::x}}。');
    server.failNext.add(true);
    try {
      await env.session.send('第三拍会失败').toList();
    } on Object {
      // Stream may also surface error directly depending on phase.
    }
    expect(env.rt.progress.variables(env.branchId)['mood'], 'tense',
        reason: '生成失败的回合其 setvar 不能落库');
    expect(env.rt.progress.variables(env.branchId).containsKey('dirty_var'), isFalse);
    final List<Message> afterFailMsgs = env.rt.messages.tail(branchId: env.branchId, limit: 100);
    expect(afterFailMsgs.where((Message m) => m.content.contains('broken')), isEmpty);

    // First undo removes the leftover player draft from failed turn 3 (mood still tense);
    // second undo removes turn 2 and restores its pre-turn anchor 'calm'.
    final String? undoneDraft = env.session.undoLastMessage();
    expect(undoneDraft, isNotNull);
    expect(env.rt.progress.variables(env.branchId)['mood'], 'tense');
    final String? undoneTurn = env.session.undoLastMessage();
    expect(undoneTurn, isNotNull, reason: '第二次 undoLastMessage 撤销回合 2');
    expect(env.rt.progress.variables(env.branchId)['mood'], 'calm',
        reason: 'undo 回合 2 后变量恢复到该回合之前快照');

    // Re-send turn 2 with setvar -> mood tense; regenerate swipe with preset
    // without setvar -> switching to the new candidate restores mood calm; swipe
    // back to slot 0 re-applies its own setvar candidate snapshot.
    _upsertPreset(env, '重发第二拍{{setvar::mood::tense}}。');
    await env.session.send('再次第二拍').toList();
    expect(env.rt.progress.variables(env.branchId)['mood'], 'tense');
    final List<Message> allMsgs = env.rt.messages.tail(branchId: env.branchId, limit: 20);
    final Message reply2 = allMsgs.lastWhere((Message m) => !m.isPlayer);

    _upsertPreset(env, '只写自然语言不含变量赋值。');
    await env.session.regenerateSwipe(reply2.id, autoSwitch: true);
    expect(env.rt.progress.variables(env.branchId)['mood'], 'calm',
        reason: '切到不含 setvar 的新 Swipe 候选后变量回到该拍前快照值');
    await env.session.swipeTo(reply2.id, 0);
    expect(env.rt.progress.variables(env.branchId)['mood'], 'tense',
        reason: '切回带 setvar 的 0 号候选恢复该候选对应的变量结果');

    // Fork isolation at an early anchor.
    final Branch forked = env.session.forkAt(1, '早期分叉');
    expect(forked.id, isNot(originalBranchId));
    expect(env.session.branch.id, forked.id);
    final String forkBranchId = forked.id;
    final Map<String, Object?> sourceVarsAtFork = env.rt.progress.variables(originalBranchId);
    env.rt.progress
        .writeVariables(forkBranchId, <String, Object?>{'branch_only': 'fork_value'}, _now);
    expect(env.rt.progress.variables(forkBranchId)['branch_only'], 'fork_value');
    expect(env.rt.progress.variables(originalBranchId)['branch_only'], isNull);
    expect(env.rt.progress.variables(originalBranchId), equals(sourceVarsAtFork));
  });

  test('P-04 正则：input 只改发送副本不改玩家 DB 原文，promptOnly 深度边界精确，display 只改屏幕', () async {
    final _Server server = await _Server.start(reply: '回复里出现 DISPLAY_ONLY_TOKEN 原样保留');
    addTearDown(server.close);
    final _Env env = _env(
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
    addTearDown(env.close);

    _upsertPreset(env, '基础扮演提示');
    env.rt.regexes.upsert(RegexRule(
      id: 'r_input_1',
      name: '输入捕获替换',
      pattern: '/输入暗号(\\w+)/gi',
      replacement: '输入已转写:\$1',
      stage: RegexStage.input,
      placement: 'userInput',
      order: 1,
    ));
    env.rt.regexes.upsert(RegexRule(
      id: 'r_prompt_depth',
      name: '深度遮罩',
      pattern: '/MID_MARK/g',
      replacement: 'DEPTH_MASKED',
      stage: RegexStage.prompt,
      placement: 'prompt',
      promptOnly: true,
      minDepth: 1,
      maxDepth: 3,
      order: 2,
    ));
    env.rt.regexes.upsert(RegexRule(
      id: 'r_display_only',
      name: '仅显示隐藏',
      pattern: '/DISPLAY_ONLY_TOKEN/g',
      replacement: '屏幕已隐藏',
      stage: RegexStage.display,
      placement: 'display',
      displayOnly: true,
      order: 3,
    ));

    _seed(env, <String>[
      'HIST_1 MID_MARK', // oldest seeded: depth 5 (outside 1..3)
      'HIST_2 MID_MARK', // depth 4 (outside)
      'HIST_3 MID_MARK', // depth 3 (inside -> masked)
      'HIST_4 MID_MARK', // depth 2 (inside -> masked)
      'HIST_5 MID_MARK', // depth 1 (inside -> masked)
      'HIST_6 MID_MARK', // latest seeded: depth 0 of history? With new input appended chatLen=7 -> depth 1? Compute dynamically below.
    ]);

    await env.session.send('请处理输入暗号abc').toList();

    // DB stores user's original input, NOT regexed output.
    final List<Message> stored = env.rt.messages.tail(branchId: env.branchId, limit: 20);
    final Message lastUser = stored.lastWhere((Message m) => m.role == MessageRole.user);
    expect(lastUser.content, '请处理输入暗号abc', reason: 'input 正则默认不落库，DB 保存用户原始输入');
    expect(_allText(server.bodies.first), contains('输入已转写:abc'),
        reason: '发往假服务器的 prompt 应用了带 flags 与 \$1 捕获的 input 规则');

    // Every history message check against its actual logical message depth in
    // the sent body: 0 = last message (including the new player input).
    final List<Map<String, Object?>> sentMsgs = _msgs(server.bodies.first);
    for (int seq = 1; seq <= 6; seq += 1) {
      final String tag = 'HIST_$seq ';
      final int idx =
          sentMsgs.indexWhere((Map<String, Object?> m) => '${m['content']}'.contains(tag));
      expect(idx, isNonNegative,
          reason: '缺少 $tag；实际发送消息=${sentMsgs.map((m) => '${m['role']}:${m['content']}').toList()}');
      final int logicalDepth = sentMsgs.length - 1 - idx;
      final bool shouldMask = logicalDepth >= 1 && logicalDepth <= 3;
      final String content = '${sentMsgs[idx]['content']}';
      if (shouldMask) {
        expect(content, contains('DEPTH_MASKED'), reason: 'depth=$logicalDepth 在 min1..max3 内');
        expect(content, isNot(contains('MID_MARK')));
      } else {
        expect(content, contains('MID_MARK'), reason: 'depth=$logicalDepth 在范围外不应被替换');
      }
    }

    // Server returns text containing display-only token; DB & prompt keep raw.
    await env.session.send('再发一拍').toList();
    final List<Message> msgsNow = env.rt.messages.tail(branchId: env.branchId, limit: 10);
    final Message assistant = msgsNow.lastWhere((Message m) => !m.isPlayer);
    expect(assistant.content, contains('DISPLAY_ONLY_TOKEN'));
    expect(assistant.content, isNot(contains('屏幕已隐藏')),
        reason: 'displayOnly 正则绝不写进 messages.content');
    final List<Map<String, Object?>> turn3Requests = server.bodies
        .where((Map<String, Object?> b) =>
            _msgs(b).any((Map<String, Object?> m) => m['content'] == '再发一拍'))
        .toList(growable: false);
    expect(turn3Requests, isNotEmpty);
    final String turn3Prompt = _allText(turn3Requests.last);
    expect(turn3Prompt, contains('DISPLAY_ONLY_TOKEN'),
        reason: 'displayOnly 正则绝不从发给模型的 prompt 历史里删掉原文');
    expect(turn3Prompt, isNot(contains('屏幕已隐藏')), reason: 'displayOnly 正则替换结果绝不进入发给模型的 prompt');
    expect(sessionDisplay(env.session, assistant.content), '回复里出现 屏幕已隐藏 原样保留',
        reason: 'UI display 变换输出隐藏后的文本');
  });

  test('P-05 lore：constant 不被软帽吃掉，概率未中给 roll 与阈值且可临时忽略概率试注', () async {
    final _Server server = await _Server.start();
    addTearDown(server.close);
    final _Env env = _env(
      server.baseUrl,
      settings: const StorySettings(
        promptMode: PromptMode.tavernCompat,
        streamingEnabled: false,
        suggestionsEnabled: false,
        suggestionsMode: 'manual',
        summarizeEveryTurns: 1000,
        maxContextTokens: 2200,
        loreBudgetRatio: 0.05,
      ),
    );
    addTearDown(env.close);

    _upsertPreset(env, '世界书测试主提示');
    env.rt.worlds.upsertLore(LoreEntry(
      id: 'lore_const_big',
      worldId: 'w1',
      title: '常驻大条目',
      content: 'CONST_LORE_TOKEN ${List<String>.filled(40, '海港城的古老钟声与潮位规则记录。').join()}',
      constant: true,
      position: kLorePosBeforeChar,
    ));
    env.rt.worlds.upsertLore(LoreEntry(
      id: 'lore_prob_zero',
      worldId: 'w1',
      title: '概率零词条',
      content: 'PROB_BYPASS_LORE_TOKEN 只有忽略概率时才会注入。',
      constant: false,
      probability: 0,
      keys: const <String>['雨'],
      position: kLorePosAfterChar,
    ));

    final CompiledPrompt preview1 = env.session.preview('今晚雨很大');
    final CompiledPromptItem missRow =
        preview1.items.firstWhere((CompiledPromptItem e) => e.loreEntryId == 'lore_prob_zero');
    expect(missRow.decision, BlockDecision.dropped);
    expect(missRow.reason, 'probability_miss');
    expect(missRow.reasonDetail, isNotNull);
    expect(missRow.reasonDetail, contains('threshold=0'));

    await env.session.send('今晚雨很大').toList();
    expect(_allText(server.bodies.first), contains('CONST_LORE_TOKEN'),
        reason: 'constant 条目在 lore 软帽之外受保护不被静默吃掉');
    expect(_allText(server.bodies.first), isNot(contains('PROB_BYPASS_LORE_TOKEN')));

    env.session.setTemporaryIgnoreLoreProbabilityIds(<String>{'lore_prob_zero'});
    await env.session.send('今晚雨更大了').toList();
    expect(_allText(server.bodies.last), contains('PROB_BYPASS_LORE_TOKEN'),
        reason: '打开下次忽略概率临时开关后，下一轮请求立即包含该词条');
  });

  test('P-06 全字段夹具：原字段精确入槽、正则世界书 key 命中、creator_notes 默认关且可显式开启', () async {
    final _Server server = await _Server.start();
    addTearDown(server.close);
    final _Env env = _env(server.baseUrl);
    addTearDown(env.close);

    final String jsonText = File('test/fixtures/tavern_card_full_v3.json').readAsStringSync();
    final CharacterCard card = parseCharacterCardJson(jsonText)!;
    expect(card.alternateGreetings, hasLength(3));

    final Character base = env.rt.worlds.characterById(env.charId)!;
    env.rt.worlds.upsertCharacter(Character(
      id: base.id,
      worldId: base.worldId,
      name: card.name,
      persona: card.description,
      speechStyle: '',
      background: '',
      importance: 5,
      cardJson: card.raw,
      extra: <String, Object?>{
        'cardDescription': card.description,
        'cardPersonality': card.personality,
        'scenario': card.scenario,
        'messageExample': card.messageExample,
        'systemPrompt': card.systemPrompt,
        'postHistoryInstructions': card.postHistoryInstructions,
        'creatorNotes': card.creatorNotes,
        'depthPrompt': card.depthPrompt,
        'injectCreatorNotes': false,
      },
    ));
    env.rt.worlds.upsertLore(LoreEntry(
      id: 'book_const',
      worldId: 'w1',
      title: '灯塔常驻',
      content: 'LORE_CONSTANT_ENTRY_TOKEN',
      constant: true,
      position: kLorePosBeforeChar,
    ));
    env.rt.worlds.upsertLore(LoreEntry(
      id: 'book_regex',
      worldId: 'w1',
      title: '暗语正则词条',
      content: 'LORE_REGEX_KEY_ENTRY_TOKEN',
      useRegex: true,
      keys: const <String>['雨夜暗语[A-Z]+'],
      position: kLorePosAfterChar,
      probability: 100,
    ));

    env.rt.presets.upsert(Preset(
      id: 'card_p',
      storyId: env.storyId,
      name: '卡字段预设',
      isDefault: true,
      promptOrder: const <String>[
        'main',
        'charDescription',
        'charPersonality',
        'scenario',
        'dialogueExamples',
        'personaDescription',
        'chatHistory',
      ],
      blocks: const <PresetBlock>[
        PresetBlock(identifier: 'main', name: '主提示', content: 'CARD_TEST_MAIN_PROMPT'),
        PresetBlock(identifier: 'charDescription', name: '角色描述', marker: 'charDescription'),
        PresetBlock(identifier: 'charPersonality', name: '性格', marker: 'charPersonality'),
        PresetBlock(identifier: 'scenario', name: '场景', marker: 'scenario'),
        PresetBlock(identifier: 'dialogueExamples', name: '样例', marker: 'dialogueExamples'),
        PresetBlock(identifier: 'personaDescription', name: '玩家', marker: 'personaDescription'),
        PresetBlock(identifier: 'chatHistory', name: '历史', marker: 'chatHistory'),
      ],
      createdAt: _now,
      updatedAt: _now,
    ));
    env.session.load();

    await env.session.send('雨夜暗语XYZ出现了').toList();
    final String bodyText = _allText(server.bodies.first);
    expect(bodyText, contains('CARD_DESCRIPTION_FULL_FIELD'));
    expect(bodyText, contains('PERSONALITY_TOKEN_101'));
    expect(bodyText, contains('CARD_SCENARIO_FULL_FIELD'));
    expect(bodyText, contains('MES_EXAMPLE_BLOCK_ONE'));
    expect(bodyText, contains('MES_EXAMPLE_BLOCK_TWO'));
    expect(bodyText, contains('MES_EXAMPLE_BLOCK_THREE'));
    expect(bodyText, contains('SYS_PROMPT_TOKEN_303'));
    expect(bodyText, contains('POST_HIST_TOKEN_404'));
    expect(bodyText, contains('DEPTH_PROMPT_TOKEN_505'));
    expect(bodyText, contains('LORE_REGEX_KEY_ENTRY_TOKEN'));
    expect(bodyText, contains('干净玩家Persona描述_PERSONA_CLEAN'));
    expect(bodyText, isNot(contains('CREATOR_NOTE_SECRET_202')),
        reason: 'creator_notes 默认绝不注入模型 prompt');
    expect(bodyText, isNot(contains('CUSTOM_KEEP_ME_TOKEN_606')), reason: '未知 extensions 字段仅保留不注入');

    final int depthPromptIdx = _msgs(server.bodies.first).indexWhere(
        (Map<String, Object?> m) => '${m['content']}'.contains('DEPTH_PROMPT_TOKEN_505'));
    expect(depthPromptIdx, isNonNegative);
    expect(_msgs(server.bodies.first)[depthPromptIdx]['role'], 'assistant');

    // Explicit opt-in creator_notes switch turns injection on.
    final Character c1 = env.rt.worlds.characterById(env.charId)!;
    final Map<String, Object?> ex = Map<String, Object?>.of(c1.extra)
      ..['injectCreatorNotes'] = true;
    env.rt.worlds.upsertCharacter(c1.copyWith(extra: ex));
    env.session.load();
    await env.session.send('第二轮').toList();
    expect(_allText(server.bodies.last), contains('CREATOR_NOTE_SECRET_202'),
        reason: '用户显式勾选注入作者说明后应出现在 prompt 里');
  });
}

String sessionDisplay(StorySession session, String text) => session.applyDisplayRegex(text);
