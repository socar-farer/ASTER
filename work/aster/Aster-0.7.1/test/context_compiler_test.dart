// 保护不变式：玩家这一回合的输入永远完整进入 prompt（宁可少给历史，也不能回答
// 一个被截断的问题）；预算内的块必须全量保留，超预算时只允许裁剪 transcript 并
// 在 trace 里留痕；required 安全文案宁可溢出也要保留；最终请求是「一条静态 system
// 前缀 + 标准 user/assistant 转录 + 尾随 user」，不再把历史压平成单条 user。
import 'package:flutter_test/flutter_test.dart';

import 'package:aster_rp/core/context/context_compiler.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/style.dart';
import 'package:aster_rp/core/domain/world.dart';

final DateTime t0 = DateTime.utc(2026, 1, 1, 12);
const ContextCompiler compiler = ContextCompiler();

Story storyOf({
  int maxContextTokens = 6000,
  int reservedOutputTokens = 900,
  bool allowModelStateWrites = true,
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
        allowModelStateWrites: allowModelStateWrites,
      ),
    );

final World world = World(
  id: 'w1',
  title: '雾港 1927',
  premise: '雨下了三个月。',
  setting: '蒸汽船时代的港口。',
  rules: '没有超自然力量。',
  tone: '克制、阴冷',
  createdAt: t0,
  updatedAt: t0,
);

final Persona persona = Persona(id: 'p1', worldId: 'w1', name: '沈默');

final Character castMember = Character(
  id: 'c1',
  worldId: 'w1',
  name: '林合',
  role: '夜班文书',
  persona: '说话慢。',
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

CompileRequest requestOf({
  Story? story,
  List<Message> transcript = const <Message>[],
  String playerInput = '我推开门。',
  List<LoreEntry> lore = const <LoreEntry>[],
  List<MemoryRecord> memories = const <MemoryRecord>[],
  List<MemoryRecord> sharedMemories = const <MemoryRecord>[],
  StoryState? state,
  StyleProfile? style,
  String threadsDigest = '',
}) =>
    CompileRequest(
      story: story ?? storyOf(),
      world: world,
      characters: <Character>[castMember],
      persona: persona,
      state: state ?? StoryState.empty(),
      transcript: transcript,
      playerInput: playerInput,
      lore: lore,
      memories: memories,
      sharedMemories: sharedMemories,
      threadsDigest: threadsDigest,
      style: style,
    );

/// 编译结果最多一条 system 消息（所有静态块合并成的缓存前缀），且排在最前。
void expectSingleStaticPrefix(CompiledPrompt p) {
  expect(p.messages, isNotEmpty, reason: '编译结果不能为空，否则模型请求没有内容');
  expect(p.messages.first.role, 'system', reason: '第一条必须是给 prompt cache 的静态前缀');
  expect(p.messages.where((PromptMessage m) => m.role == 'system').length, 1,
      reason: '所有静态块合并成唯一一条 system，多余的 system 会打断缓存前缀');
}

/// 把所有消息正文按顺序拼起来，用来判断某段文字在 prompt 中的先后位置。
/// 转录现在是多条消息，所以不能再只看 messages.last。
String allText(CompiledPrompt p) =>
    p.messages.map((PromptMessage m) => m.content).join('\n\n');

/// 静态块现在合并成唯一一条 system 前缀，这里仍把所有 system 正文拼起来，
/// 这样断言某个 section 的文字时不依赖它落在前缀里的第几段。
String systemText(CompiledPrompt p) => p.messages
    .where((PromptMessage m) => m.role == 'system')
    .map((PromptMessage m) => m.content)
    .join('\n\n');

void main() {
  group('ContextCompiler 预算与裁剪', () {
    test('玩家输入永不裁剪，即使已经远超预算', () {
      final String input = '他' * 2000;
      final CompiledPrompt p = compiler.compile(requestOf(
        story: storyOf(maxContextTokens: 200, reservedOutputTokens: 0),
        playerInput: input,
      ));
      final PromptMessage last = p.messages.last;
      expect(last.role, 'user', reason: '玩家最新输入必须作为最后一条 user 消息交给模型');
      expect(last.content.trimRight().endsWith(input), isTrue,
          reason: '回复一个被截断的问题比少给历史更糟，输入必须完整保留在 prompt 末尾');
      expect(
        p.messages.where((PromptMessage m) => m.content.contains(input)).length,
        1,
        reason: '玩家输入只能出现一次，重复注入会让模型以为玩家说了两遍',
      );
      final TraceEntry player =
          p.trace.entries.firstWhere((TraceEntry e) => e.source == 'player');
      expect(player.section, ContextSection.playerInput,
          reason: 'trace 必须把玩家输入单独记在 playerInput 段');
      expect(player.decision, BlockDecision.kept, reason: '玩家输入必须是 kept 而不是 trimmed');
      expect(player.tokens, greaterThan(0), reason: '玩家输入的 token 用量必须被真实计入预算');
      expect(p.trace.warnings.join(), contains('player input is very large'),
          reason: '超大输入应给出质量下降的警告');
    });

    test('预算充足时所有块都 kept，没有任何丢弃或裁剪', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        story: storyOf(maxContextTokens: 100000, reservedOutputTokens: 900),
        transcript: <Message>[
          messageOf(1, '雨敲在窗上。', role: MessageRole.narrator),
          messageOf(2, '你来了。'),
        ],
        state: StoryState(<String, Object?>{'hp': 10}, revision: 3),
      ));
      expect(p.trace.count(BlockDecision.dropped), 0, reason: '预算足够时不应丢弃任何上下文');
      expect(p.trace.count(BlockDecision.trimmed), 0, reason: '预算足够时不应裁剪转录');
      expect(p.trace.count(BlockDecision.overflow), 0, reason: '预算足够时不应出现 required 溢出');
      expect(p.trace.usedTokens, lessThanOrEqualTo(p.trace.budgetTokens),
          reason: 'trace 记录的使用量不得超过预算上限');
      expect(p.stateRevision, 3, reason: '必须告诉模型它看到的是哪个 revision');
    });

    test('超预算时 transcript 被 trimmed，并在 trace 留下 originalTokens 与 note', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        story: storyOf(
          // 预算要盖过必选块（含写作守护栏）但远小于 3000 字的转录，
          // 这样转录落在“部分保留”区间而不是被整段丢弃。
          maxContextTokens: 800,
          reservedOutputTokens: 0,
          allowModelStateWrites: false,
        ),
        transcript: <Message>[
          messageOf(1, '雨' * 3000),
          messageOf(2, '短句。'),
        ],
      ));
      final List<TraceEntry> trimmed = p.trace.entries
          .where((TraceEntry e) => e.decision == BlockDecision.trimmed)
          .toList();
      expect(trimmed, isNotEmpty, reason: 'transcript 是唯一允许部分保留的段落，超预算必须裁剪它');
      expect(trimmed.first.section, ContextSection.transcript,
          reason: '被裁剪的必须是 transcript，而不是安全文案');
      expect(trimmed.first.originalTokens, greaterThan(trimmed.first.tokens),
          reason: 'trace 必须能说明"原来多大、实际用了多大"');
      expect(trimmed.first.note, isNotNull, reason: '裁剪原因（剩余预算）必须记录，便于复盘');
      expect(p.messages.last.content, contains('truncated'),
          reason: '裁剪后的文本应带可识别的截断标记');
      expect(p.trace.usedTokens, lessThanOrEqualTo(p.trace.budgetTokens),
          reason: '裁剪后仍在预算内，否则说明预算计算有误');
    });

    test('required 块超预算时保留并记 overflow 警告', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        story: storyOf(maxContextTokens: 200, reservedOutputTokens: 0),
        playerInput: '嗯。',
      ));
      expect(p.trace.count(BlockDecision.overflow), greaterThan(0),
          reason: '输出契约是安全文案，装不下也必须保留并显式记录溢出');
      expect(
        p.trace.warnings.any((String w) => w.contains('overflowed the budget')),
        isTrue,
        reason: '溢出必须在 trace.warnings 里可见，不能静默超预算',
      );
    });
  });

  group('ContextCompiler 组装', () {
    test('最终消息以唯一 system 前缀开头，其余是 user/assistant 交替', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        transcript: <Message>[
          messageOf(1, '我推开门。'),
          messageOf(2, '林合抬头看你。', role: MessageRole.character, characterId: 'c1'),
        ],
        playerInput: '我说：走吧。',
      ));
      expectSingleStaticPrefix(p);
      expect(
        p.messages.skip(1).map((PromptMessage m) => m.role).toList(),
        <String>['user', 'assistant', 'user'],
        reason: '转录逐条渲染成标准 role，本轮玩家输入收尾；不再压平成单条 user',
      );
    });

    test('转录逐条渲染：旁白与角色台词是 assistant，顺序为旧到新', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        transcript: <Message>[
          messageOf(1, '第一句。', role: MessageRole.narrator),
          messageOf(2, '第二句。', role: MessageRole.character, characterId: 'c1'),
        ],
        playerInput: '我的最新一句。',
      ));
      final List<PromptMessage> tail = p.messages.skip(1).toList();
      expect(tail.length, 3,
          reason: '旁白与角色是两个说话人，即使同为 assistant 也不能合并成一条');
      expect(tail[0].role, 'assistant', reason: '旁白由模型叙述，必须是 assistant');
      expect(tail[0].name, isNull, reason: '旁白在场内没有名字，name 应为 null');
      expect(tail[1].role, 'assistant');
      expect(tail[1].name, '林合', reason: '角色台词要带说话人名字，模型才知道是谁在说');
      expect(tail[2].role, 'user', reason: '玩家这一轮的输入必须是最后一条');
      final String body = allText(p);
      final int a = body.indexOf('第一句。');
      final int b = body.indexOf('第二句。');
      expect(a, isNonNegative, reason: 'transcript 必须出现在 prompt 里');
      expect(a < b, isTrue, reason: '转录必须按旧到新的顺序排列');
    });

    test('玩家最新输入是最后一条 user，且只出现一次', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        transcript: <Message>[
          messageOf(1, '第一句。', role: MessageRole.narrator),
          messageOf(2, '第二句。', role: MessageRole.narrator),
        ],
        playerInput: '我的最新一句。',
      ));
      expect(p.messages.last.role, 'user', reason: '玩家发言必须是最后一条消息');
      final String body = allText(p);
      final int b = body.indexOf('第二句。');
      final int c = body.indexOf('我的最新一句。');
      expect(c, isNonNegative, reason: '玩家输入必须出现在 prompt 里');
      expect(b < c, isTrue, reason: '玩家最新输入必须排在转录之后');
      expect(p.messages.last.content.trimRight().endsWith('我的最新一句。'), isTrue,
          reason: '玩家输入必须是 prompt 的最后一段，否则模型会把旧台词当成本轮指令');
      expect(body.split('我的最新一句。').length - 1, 1,
          reason: '玩家输入只能出现一次，重复注入会让模型以为玩家说了两遍');
    });

    test('lore 只在关键词命中时注入，并记录来源', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        playerInput: '雾港今晚还会死人吗？',
        lore: <LoreEntry>[
          const LoreEntry(
            id: 'l1',
            worldId: 'w1',
            title: '雾港',
            content: '每晚少一个人。',
            keys: <String>['雾港'],
            priority: 3,
          ),
          const LoreEntry(
            id: 'l2',
            worldId: 'w1',
            title: '无关条目',
            content: '不应出现。',
            keys: <String>['月球'],
          ),
        ],
      ));
      final List<String> sources = p.trace.entries.map((TraceEntry e) => e.source).toList();
      expect(sources, contains('lore:雾港'), reason: '命中关键词的词条必须进入上下文');
      expect(sources, isNot(contains('lore:无关条目')), reason: '未命中的词条不能白白占预算');
    });

    test('memories 与 threadsDigest 进入 narrative 段并参与预算', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        threadsDigest: '线索：丢失的第十二个人。',
        memories: <MemoryRecord>[
          MemoryRecord(
            id: 'mem1',
            storyId: 's1',
            layer: MemoryLayer.scene,
            content: '林合在说谎。',
            createdAt: t0,
          ),
        ],
      ));
      final List<TraceEntry> narrative = p.trace.entries
          .where((TraceEntry e) => e.section == ContextSection.narrative)
          .toList();
      expect(narrative.map((TraceEntry e) => e.source), contains('mem.scene'),
          reason: '记忆块必须有来源标记，才能在"为什么发送"面板里解释');
      expect(systemText(p), contains('线索：丢失的第十二个人。'),
          reason: '剧情摘要必须进入系统指令段');
    });

    test('style 存在时注入 styleGuide，不存在时不产生该段', () {
      final CompiledPrompt withStyle = compiler.compile(requestOf(
        style: const StyleProfile(
          id: 'st1',
          name: '冷雨',
          narrativeStyle: '短句，冷。',
          bannedPhrases: <String>['不禁'],
        ),
      ));
      expect(systemText(withStyle), contains('短句，冷。'),
          reason: '风格指令必须出现在 system 段');
      expect(systemText(withStyle), contains('不禁'),
          reason: '禁用短语应被写进约束，否则风格档案形同虚设');

      final CompiledPrompt without = compiler.compile(requestOf());
      expect(without.trace.entries.map((TraceEntry e) => e.section),
          isNot(contains(ContextSection.styleGuide)),
          reason: '没有风格档案时不应凭空产生 styleGuide 块');
    });
  });

  group('共享角色记忆', () {
    MemoryRecord shared(String id, String content, {MemoryLayer layer = MemoryLayer.canon}) =>
        MemoryRecord(
          id: id,
          layer: layer,
          content: content,
          createdAt: t0,
          scope: MemoryScope.character,
          ownerCharacterId: 'identity.linhe',
          sourceStoryId: 's1',
          status: MemoryStatus.active,
          updatedAt: t0,
        );

    test('共享记忆在故事记忆之前注入，并在 trace 中区分来源', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        sharedMemories: <MemoryRecord>[
          shared('shared1', '林合左眼有旧伤。'),
        ],
        memories: <MemoryRecord>[
          MemoryRecord(
            id: 'm1',
            storyId: 's1',
            layer: MemoryLayer.scene,
            content: '这一场在码头。',
            createdAt: t0,
          ),
        ],
        transcript: <Message>[
          messageOf(1, '雨敲在窗上。', role: MessageRole.narrator),
        ],
      ));
      final String text = systemText(p);
      expect(text, contains('【角色长期记忆（跨故事共享）】'));
      expect(text.indexOf('林合左眼有旧伤。'), lessThan(text.indexOf('这一场在码头。')),
          reason: '稳定的角色事实应先于故事情节摘要');
      final List<String> sources =
          p.trace.entries.map((TraceEntry e) => e.source).toList();
      expect(sources, contains('mem.shared.canon'));
      expect(sources, contains('mem.scene'));
    });

    test('共享记忆同样受预算裁剪，而不是免检注入', () {
      final CompiledPrompt tight = compiler.compile(requestOf(
        story: storyOf(maxContextTokens: 400, reservedOutputTokens: 0),
        sharedMemories: <MemoryRecord>[
          shared('s1', '很长的共享事实。' * 200),
        ],
        playerInput: '我推开门。',
      ));
      expect(
        tight.trace.entries
            .where((TraceEntry e) => e.source.startsWith('mem.shared'))
            .every((TraceEntry e) => e.decision != BlockDecision.kept),
        isTrue,
        reason: '预算不足时共享记忆应被丢弃或裁剪，trace 必须记录',
      );
    });
  });
}
