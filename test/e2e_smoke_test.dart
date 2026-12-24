// 不变式（0.2.0 端到端冒烟）：
// 一条真实链路必须能靠公开 API 走通——从一张真的 PNG 角色卡里读出 V2 内容，建成世界/故事/
// 文风，再跑一轮带 OOC 的生成（旁白与台词分开、机器可读块不外泄），随后两次刷卡与一次单块
// 编辑都要让「分支版本、世界状态、候选快照、派生记忆」保持同一套事实，任何一环脱节都会让
// 读者看到与状态不一致的故事。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/common.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/message_swipe.dart';
import 'package:aster_rp/core/domain/narrative_segments.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/style.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/core/tavern/character_card.dart';
import 'package:aster_rp/core/tavern/png_chunks.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';

/// 确定性 id：同一微秒内 newId() 会重复，测试必须自己发号。
class _SeqIds {
  int _n = 0;

  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

class _FixedClock implements Clock {
  _FixedClock(this._now);

  final DateTime _now;

  @override
  DateTime nowUtc() => _now;

  @override
  int nowMs() => _now.millisecondsSinceEpoch;
}

/// 按「第 n 次调用」返回不同脚本，并记录每次请求的假适配器。
/// stream 用于首轮生成，complete 用于再生成候选。
class _RecordingAdapter implements TextAdapter {
  _RecordingAdapter(this.script);

  final List<String> script;
  final List<GenerationRequest> requests = <GenerationRequest>[];
  int _calls = 0;

  String _next() => script[_calls++ % script.length];

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    requests.add(request);
    yield GenerationChunk(delta: _next());
    yield const GenerationChunk(
      done: true,
      finishReason: 'stop',
      usage: TokenUsage(promptTokens: 100, completionTokens: 20),
    );
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    requests.add(request);
    return GenerationResult(
      text: _next(),
      usage: const TokenUsage(promptTokens: 100, completionTokens: 20),
      finishReason: 'stop',
      model: request.model,
    );
  }

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {}
}

/// 在 IEND 之前插入一个 `tEXt`/`chara` 块（PNG 规范允许 tEXt 出现在 IDAT 之后）。
Uint8List _injectChara(Uint8List png, String json) {
  final List<int> payload = <int>[
    ...latin1.encode('chara'),
    0,
    ...latin1.encode(base64.encode(utf8.encode(json))),
  ];
  final List<int> typeAndData = <int>[...latin1.encode('tEXt'), ...payload];
  final int crc = pngCrc32(typeAndData);
  final List<int> chunk = <int>[
    (payload.length >> 24) & 0xFF,
    (payload.length >> 16) & 0xFF,
    (payload.length >> 8) & 0xFF,
    payload.length & 0xFF,
    ...typeAndData,
    (crc >> 24) & 0xFF,
    (crc >> 16) & 0xFF,
    (crc >> 8) & 0xFF,
    crc & 0xFF,
  ];
  // IEND 是最后 12 字节（长度 0 + 类型 + CRC），把新块插在它前面。
  return Uint8List.fromList(<int>[
    ...png.sublist(0, png.length - 12),
    ...chunk,
    ...png.sublist(png.length - 12),
  ]);
}

Map<String, Object?> _cardJson() => <String, Object?>{
      'spec': 'chara_card_v2',
      'data': <String, Object?>{
        'name': '林合',
        'description': '雨港警局的年轻警探，习惯先看别人的手。',
        'personality': '寡言、克制，问话前会先沉默一会儿。',
        'first_mes': '雨还在下。她把湿透的伞靠在门边，没有看你。',
        'alternate_greetings': <String>[
          '她把伞收起来，水滴在门槛上连成一条线。',
          '灯没有亮。她在暗处先开了口。',
        ],
        'mes_example': '<START>\n{{user}}: 你等了很久？\n{{char}}: 嗯。',
        'character_book': <String, Object?>{
          'name': '雾港设定',
          'entries': <Object?>[
            <String, Object?>{
              'keys': <String>['账本'],
              'content': '账本记着码头每一笔货，最后一页被撕掉了。',
              'enabled': true,
            },
          ],
        },
      },
    };

const String _narrationFirst = '雨敲在窗上。';
const String _dialogueFirst = '你迟到了。';
const String _ooc = '让气氛更冷';

String _replyOne() => '<seg kind="narration">$_narrationFirst</seg>'
    '<seg kind="dialogue" speaker="林合">$_dialogueFirst</seg>'
    '\n```state\n{"set":{"scene.weather":"大雨"}}\n```';

String _candidateTwo() => '<seg kind="narration">她熄了灯。</seg>'
    '<seg kind="dialogue" speaker="林合">先坐。</seg>'
    '\n```state\n{"set":{"scene.light":"灭"}}\n```';

String _candidateThree() => '<seg kind="narration">账本被合上。</seg>'
    '\n```state\n{"increment":{"flags.rainLevel":2}}\n```';

/// 一套共享 fixture：世界 / 角色（带口癖与主题色）/ 故事（3 条开场白 + 绑文风）/
/// 主线 / 初始快照 / 已启用接口与授权 / 已 load 的会话。
class _Harness {
  _Harness({
    required this.db,
    required this.rt,
    required this.adapter,
    required this.worldId,
    required this.characterId,
    required this.styleId,
    required this.storyId,
    required this.branchId,
    required this.providerId,
    required this.session,
  });

  final AppDatabase db;
  final AppRuntime rt;
  final _RecordingAdapter adapter;
  final String worldId;
  final String characterId;
  final String styleId;
  final String storyId;
  final String branchId;
  final String providerId;
  final StorySession session;

  void dispose() {
    rt.close();
    db.close();
  }
}

final DateTime _t0 = DateTime.utc(2026, 11, 24, 9);

_Harness _buildHarness({required List<String> script}) {
  final AppDatabase db = AppDatabase.inMemory();
  final _RecordingAdapter adapter = _RecordingAdapter(script);
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    clock: _FixedClock(_t0),
    secrets: MemorySecretStore(),
    newId: _SeqIds().call,
    textAdapterOverride: (ProviderProfile _) => adapter,
  );

  final String worldId = rt.newId();
  rt.worlds.upsert(World(
    id: worldId,
    title: '雾港',
    premise: '雨夜的码头',
    setting: '1927 年，南方港城',
    rules: '没有超自然力量',
    tone: '冷静、克制、潮湿',
    createdAt: _t0,
    updatedAt: _t0,
  ));

  final String characterId = rt.newId();
  rt.worlds.upsertCharacter(Character(
    id: characterId,
    worldId: worldId,
    name: '林合',
    role: '警探',
    persona: '寡言，习惯先看别人的手',
    speechExamples: const <String>['你迟到了。', '先坐。'],
    themeColor: 0xFF223344,
    sortOrder: 1,
    status: EntityStatus.active,
  ));

  final String styleId = rt.newId();
  rt.styles.upsert(
    StyleProfile(
      id: styleId,
      name: '硬冷黑白',
      narrativeStyle: '短句，少形容词，动作优先。',
      dialogueStyle: '对白短，不解释情绪。',
      bannedPhrases: const <String>['不禁', '猛地'],
      samples: const <StyleSample>[
        StyleSample(
          text: '雨停了。她把手从袖口里抽出来。',
          kinds: <SampleKind>[SampleKind.story, SampleKind.dialogue],
          note: '复合',
        ),
      ],
    ),
    at: _t0,
  );

  final String storyId = rt.newId();
  final String branchId = rt.newId();
  rt.stories.create(
    Story(
      id: storyId,
      worldId: worldId,
      title: '第三个雨夜',
      personaId: rt.newId(),
      activeBranchId: branchId,
      createdAt: _t0,
      updatedAt: _t0,
      lastPlayedAt: _t0,
      settings: StorySettings(
        maxContextTokens: 4000,
        greetings: const <String>['雨还在下。', '她把伞收起来。', '灯没有亮。'],
        styleProfileId: styleId,
      ),
    ),
    Branch(
      id: branchId,
      storyId: storyId,
      name: '主线',
      headVersion: 0,
      isMain: true,
      createdAt: _t0,
    ),
  );
  rt.states.insertSnapshot(
    id: rt.newId(),
    storyId: storyId,
    branchId: branchId,
    version: 0,
    seq: 0,
    state: StoryState(<String, Object?>{
      'scene': <String, Object?>{'weather': '小雨', 'location': '码头'},
      'flags': <String, Object?>{'rainLevel': 1},
    }),
    createdAt: _t0,
  );

  final String providerId = rt.newId();
  rt.providers.upsert(
    ProviderProfile(
      id: providerId,
      name: 'fake',
      kind: ProviderKind.openAiCompatible,
      baseUrl: 'https://example.invalid/v1',
      defaultModel: 'fake-1',
      contextWindow: 8000,
      enabled: true,
      createdAt: _t0,
      updatedAt: _t0,
    ),
    at: _t0,
  );
  for (final DataCategory category in <DataCategory>[
    DataCategory.chat,
    DataCategory.memory,
  ]) {
    rt.auth.setGrant(
      storyId: storyId,
      providerId: providerId,
      category: category,
      allowed: true,
      at: _t0,
    );
  }

  final StorySession session = StorySession(rt, story: rt.stories.byId(storyId)!);
  session.load();
  return _Harness(
    db: db,
    rt: rt,
    adapter: adapter,
    worldId: worldId,
    characterId: characterId,
    styleId: styleId,
    storyId: storyId,
    branchId: branchId,
    providerId: providerId,
    session: session,
  );
}

String _systemText(GenerationRequest request) => request.messages
    .where((ChatMessage m) => m.role == 'system')
    .map((ChatMessage m) => m.content)
    .join('\n');

void main() {
  test('导入 PNG 角色卡：chara 的 Base64 还原成 V2 字段、备选开场白与内嵌世界书', () {
    final Uint8List png = File('assets/brand/char_linhe.png').readAsBytesSync();
    expect(hasPngSignature(png), isTrue, reason: '前置：角色卡底图必须是合法 PNG');
    final Uint8List cardPng = _injectChara(png, jsonEncode(_cardJson()));

    final String? payload = extractCharaPayload(cardPng);
    expect(payload, isNotNull, reason: '导入链路的第一步是能读出 chara 的 Base64 载荷');
    expect(payload, contains('chara_card_v2'), reason: '载荷必须原样保留 V2 规范标记，否则解析器会按 V1 读而丢字段');

    final CharacterCard card = parseCharacterCardPng(cardPng);
    expect(card.name, '林合', reason: '角色名是导入的锚点，错了整张卡都会绑错人');
    expect(card.specVersion, 2, reason: 'spec 标记必须被识别为 V2');
    expect(card.firstMessage, contains('雨还在下'), reason: 'first_mes 必须成为默认开场白，否则新故事会从空白开始');
    expect(card.alternateGreetings.length, 2, reason: 'alternate_greetings 必须全部保留，读者才能换开场');
    expect(card.alternateGreetings.every((String s) => s.trim().isNotEmpty), isTrue,
        reason: '备选开场白不能是空串，否则界面会出现一个点不动的选项');
    expect(splitSpeechExamples(card.messageExample), isNotEmpty,
        reason: 'mes_example 必须能拆出示例对白，供角色口癖提取使用');
    expect(card.embeddedBook?.entries, isNotEmpty, reason: '角色卡内置的世界书条目不能丢，否则设定会断档');
    expect(card.embeddedBook!.entries.first.keys, contains('账本'), reason: '世界书的关键词必须保留，否则检索永远命中不了');
  });

  test('建世界/故事/多开场白 + 绑文风：DAO 往返一致，会话能解析到该文风', () {
    final _Harness h = _buildHarness(script: <String>[_replyOne()]);
    addTearDown(h.dispose);

    final Story story = h.rt.stories.byId(h.storyId)!;
    expect(story.settings.greetings.length, 3, reason: '三条开场白必须一起落库，读者才能在新建故事时选择');
    expect(story.settings.greetings.first, '雨还在下。', reason: '开场白顺序必须稳定，第一条仍是角色卡默认开场');
    expect(story.settings.styleProfileId, h.styleId, reason: '故事必须记住绑定的文风，否则重启后会回退到默认写法');

    final Character character =
        h.rt.worlds.characters(h.worldId).firstWhere((Character c) => c.id == h.characterId);
    expect(character.speechExamples.length, 2, reason: '角色口癖示例必须落库，否则对白风格无从注入');
    expect(character.themeColor, 0xFF223344, reason: '主题色必须原样往返，界面气泡才不会被换成默认色');

    final StyleProfile? style = h.rt.styles.byId(h.styleId);
    expect(style, isNotNull, reason: '文风必须能被 DAO 读回');
    expect(style!.bannedPhrases, contains('不禁'), reason: '禁用词必须落库，否则生成时无从过滤');
    expect(style.samples.single.isComposite, isTrue, reason: '复合样例必须保留 kind 列表，否则无法优先展示');

    expect(h.session.style, isNotNull, reason: '会话必须解析出文风，写作约束才会进入系统文本');
    expect(h.session.style!.id, h.styleId, reason: '会话解析到的必须是故事绑定的那一条');
  });

  test('含 OOC 的一轮：正文流不泄漏机器块，旁白/台词分离落库，状态按补丁变化', () async {
    final _Harness h = _buildHarness(script: <String>[_replyOne()]);
    addTearDown(h.dispose);

    final List<TurnEvent> events = await h.session.send('我推门进去', directorNote: _ooc).toList();
    final String deltas = events.whereType<TurnDelta>().map((TurnDelta d) => d.text).join();
    final TurnCommitted committed = events.whereType<TurnCommitted>().single;

    // 机器语法绝不能滚到读者眼前：```state 与 <seg ...> 都必须在流式层被裁掉。
    expect(deltas, isNot(contains('```')), reason: '状态块的围栏不能滚到读者眼前');
    expect(deltas, isNot(contains('```state')), reason: '状态块本身必须被流式裁剪掉');
    expect(deltas, isNot(contains('<seg')), reason: '分段标签是机器语法，不能显示给读者');

    final Message reply = h.rt.messages.byId(committed.reply.id)!;
    expect(reply.segments.length, 2, reason: '一段旁白 + 一句台词必须被拆成两个 segment，界面才能分开排版');
    expect(reply.segments.first.kind, SegmentKind.narration, reason: '第一段应是旁白');
    expect(reply.segments[1].kind, SegmentKind.dialogue, reason: '第二段应是台词');
    expect(reply.segments[1].speakerName, '林合', reason: '台词必须带上说话人，否则读者不知道是谁在说');
    expect(reply.segments[1].text, _dialogueFirst, reason: '台词的正文必须与模型输出一致，不能被标签污染');
    expect(reply.content, contains(_narrationFirst));
    expect(reply.content, contains(_dialogueFirst));
    expect(reply.content, isNot(contains('林合：「')), reason: 'P-07 原文入史：持久化正文是自然原文，不再拼接姓名+「」包装');
    expect(reply.content, isNot(contains('<seg')), reason: '落库的正文不能残留分段标签');

    final GenerationRequest request = h.adapter.requests.single;
    final Iterable<ChatMessage> oocLines =
        request.messages.where((ChatMessage m) => m.content.contains(_ooc));
    expect(oocLines.length, 1, reason: '导演备注只能注入一次，重复会让模型过度执行');
    expect(request.messages.last.content, contains(_ooc), reason: '导演备注必须排在最后，才能压过前面的历史指令');
    expect(_systemText(request), contains('硬冷黑白'), reason: '绑定的文风必须真的进入系统文本，否则绑定只是存了个 id');

    expect(h.session.state.readString('scene.weather'), '大雨', reason: '状态补丁必须真的落到世界状态上');
    expect(h.session.state.revision, 1, reason: '一轮提交后 revision 应为 1');
    expect(h.session.headVersion, 1, reason: '一轮提交后 head_version 应为 1');
  });

  test('刷卡两次 + 单块编辑：head/状态/候选同步，派生记忆标脏，正文可改', () async {
    final _Harness h = _buildHarness(
      script: <String>[_replyOne(), _candidateTwo(), _candidateThree()],
    );
    // 本用例手动刷卡验证槽位切换；新默认自动激活由 m1_state_machine_test 覆盖。
    final Story s0 = h.rt.stories.byId(h.storyId)!;
    h.rt.stories.updateSettings(
      h.storyId,
      s0.settings.copyWith(autoSwitchNewSwipe: false),
    );
    h.session.load();
    addTearDown(h.dispose);

    final List<TurnEvent> events = await h.session.send('我推门进去', directorNote: _ooc).toList();
    final TurnCommitted committed = events.whereType<TurnCommitted>().single;
    final String replyId = committed.reply.id;

    // 派生记忆与摘要：刷卡/编辑之后必须被标脏，不能继续被静默召回。
    h.rt.memory.insert(MemoryRecord(
      id: 'mem_1',
      storyId: h.storyId,
      branchId: h.branchId,
      layer: MemoryLayer.scene,
      content: '第一晚的摘要',
      createdAt: _t0,
      fromSeq: 1,
      toSeq: 100,
    ));
    h.rt.db.db.execute(
      'INSERT INTO derived_artifacts(id, story_id, branch_id, kind, from_seq, to_seq, stale, payload, created_at) '
      'VALUES(?, ?, ?, ?, ?, ?, 0, ?, ?)',
      <Object?>[
        'art_1',
        h.storyId,
        h.branchId,
        'summary',
        1,
        100,
        '{}',
        _t0.millisecondsSinceEpoch
      ],
    );

    // ---- 第一次再生成 + 刷卡 ----
    final MessageSwipe candidateOne = await h.session.regenerateSwipe(replyId);
    expect(candidateOne.swipeIndex, 1, reason: '第一个候选必须落在 slot 1');
    expect(candidateOne.stateSnapshotId, isNotNull, reason: '带补丁的候选必须保存自己的状态快照，切过去才能还原');
    expect(h.rt.messages.byId(replyId)!.activeSwipeIndex, 0, reason: '再生成不自动激活，必须等读者刷卡');

    await h.session.swipeTo(replyId, 1);
    expect(h.rt.messages.byId(replyId)!.activeSwipeIndex, 1, reason: '刷卡后激活槽必须指向刚选中的候选');
    expect(h.session.headVersion, 2, reason: '每次刷卡必须推进一次分支版本');
    final StoryState afterFirst = h.rt.states.latest(h.branchId)!;
    expect(afterFirst.revision, 2, reason: '刷卡后最新快照的 revision 必须等于新的 head_version');
    expect(afterFirst.readString('scene.light'), '灭', reason: '第一个候选的补丁必须体现在最新状态里');
    expect(h.rt.memory.byId('mem_1')!.stale, isTrue, reason: '刷卡改变了后续剧情，覆盖该区间的派生记忆必须标脏');
    expect(
      h.rt.db.queryOne(
          'SELECT stale FROM derived_artifacts WHERE id = ?', <Object?>['art_1'])!['stale'],
      1,
      reason: '派生摘要同样必须标脏，否则会拿旧总结继续生成',
    );

    // ---- 第二次再生成 + 刷卡 ----
    final MessageSwipe candidateTwo = await h.session.regenerateSwipe(replyId);
    expect(candidateTwo.swipeIndex, 2, reason: '第二次再生成必须继续追加到 slot 2');
    await h.session.swipeTo(replyId, 2);
    expect(h.rt.messages.byId(replyId)!.activeSwipeIndex, 2, reason: '第二次刷卡后激活槽必须是 2');
    expect(h.session.headVersion, 3, reason: '第二次刷卡也必须推进分支版本');
    final StoryState afterSecond = h.rt.states.latest(h.branchId)!;
    expect(afterSecond.revision, 3, reason: '最新快照的 revision 必须继续跟随 head_version');
    expect(afterSecond.readInt('flags.rainLevel'), 3, reason: '第二个候选的补丁必须生效（基线 1 + 2）');
    expect(afterSecond.readString('scene.light'), isNull, reason: '第一个候选独有的字段必须回到基线，候选之间不能互相叠加');
    expect(afterSecond.readString('scene.weather'), '小雨', reason: '候选是从该回复之前的状态演算的，不能把上一版的天气带进来');

    // ---- 单块编辑 ----
    final String beforeEdit = h.rt.messages.byId(replyId)!.content;
    h.session.updateActiveSwipe(
      messageId: replyId,
      content: '她把账本合上，推到灯影外面。',
      segments: <NarrativeSegment>[
        NarrativeSegment.narration('她把账本合上，推到灯影外面。'),
      ],
    );
    final Message edited = h.rt.messages.byId(replyId)!;
    expect(edited.content, '她把账本合上，推到灯影外面。', reason: '人工改写必须真的替换当前槽的正文');
    expect(edited.segments.length, 1, reason: '分段也要跟着改写，不能留下旧台词');
    expect(edited.edited, isTrue, reason: '编辑标记必须置位，界面才会显示「已修改」');
    expect(h.rt.memory.byId('mem_1')!.stale, isTrue, reason: '编辑后覆盖该区间的派生记忆必须继续保持标脏');

    // 修订记录必须留痕：内容、原因、作者，且保存的是「改之前」的正文。
    final List<MessageRevision> revisions = h.rt.messages.revisions(replyId);
    expect(revisions.length, 1, reason: '一次人工编辑必须恰好留下一条修订记录');
    expect(revisions.single.reason, 'segment edit', reason: '修订原因要能让界面区分「按块编辑」与模型重写');
    expect(revisions.single.editedBy, RevisionAuthor.user, reason: '这条修订是读者手动改的，作者必须是 user');
    expect(revisions.single.content, beforeEdit, reason: '修订保存的是被替换掉的旧正文，才能据此还原');

    final List<MessageSwipe> swipes = h.rt.swipes.forMessage(replyId);
    expect(swipes.length, 3, reason: '三次生成应留下三个候选槽');
    expect(swipes.map((MessageSwipe s) => s.swipeIndex), <int>[0, 1, 2],
        reason: '候选槽必须连续编号，界面才能稳定翻页');
  });
}
