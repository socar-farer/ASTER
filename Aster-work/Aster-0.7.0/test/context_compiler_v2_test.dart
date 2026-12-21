// 0.2.0 上下文编译器重构的验收用例。
//
// 这一份专门盯住重构后新增的形状保证，和 context_compiler_test.dart 里的预算
// 不变式互补：
// 1. 输出是「静态 system 前缀 + 标准 user/assistant 转录 + 尾随 user」，不再压平；
// 2. 静态前缀只出现一次、顺序固定、不含随回合变化的内容（prompt caching）；
// 3. playerInput 永远是最后一条 user 且只出现一次；
// 4. OOC 导演纸条在 playerInput 之后、作为独立消息、绝不进入转录；
// 5. 宏替换覆盖静态块与本轮输入，转录正文保持原文；
// 6. 超预算也不裁剪 playerInput。
import 'dart:io';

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

final Persona personaDetailed = Persona(
  id: 'p1',
  worldId: 'w1',
  name: '沈默',
  description: '沉默的旁听者。',
);

final Character castMember = Character(
  id: 'c1',
  worldId: 'w1',
  name: '林合',
  role: '夜班文书',
  persona: '说话慢。',
);

final Character narratorCharacter = Character(
  id: 'n1',
  worldId: 'w1',
  name: '旁白者',
  isNarrator: true,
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
  World? worldOverride,
  List<Character>? characters,
  Persona? personaOverride,
  List<Message> transcript = const <Message>[],
  String playerInput = '我推开门。',
  List<LoreEntry> lore = const <LoreEntry>[],
  List<MemoryRecord> memories = const <MemoryRecord>[],
  StoryState? state,
  StyleProfile? style,
  String threadsDigest = '',
  String? directorNote,
  Character? activeSpeaker,
  Character? narrator,
  DateTime? now,
  List<String> extraSystemNotes = const <String>[],
}) =>
    CompileRequest(
      story: story ?? storyOf(),
      world: worldOverride ?? world,
      characters: characters ?? <Character>[castMember],
      persona: personaOverride ?? persona,
      state: state ?? StoryState.empty(),
      transcript: transcript,
      playerInput: playerInput,
      lore: lore,
      memories: memories,
      threadsDigest: threadsDigest,
      style: style,
      directorNote: directorNote,
      activeSpeaker: activeSpeaker,
      narrator: narrator,
      now: now,
      extraSystemNotes: extraSystemNotes,
    );

List<String> rolesOf(CompiledPrompt p) =>
    p.messages.map((PromptMessage m) => m.role).toList(growable: false);

/// 把所有消息正文按顺序拼起来：转录现在由多条消息组成，判先后必须看整体。
String allText(CompiledPrompt p) =>
    p.messages.map((PromptMessage m) => m.content).join('\n\n@@\n\n');

/// 唯一的静态 system 前缀（断言它的内容时只看这一条）。
String prefixOf(CompiledPrompt p) => p.messages
    .firstWhere(
      (PromptMessage m) => m.role == 'system',
      orElse: () => const PromptMessage('system', ''),
    )
    .content;

/// 词条工厂：只关心 id/标题/触发词/落位，其余走默认值。
LoreEntry loreOf(
  String id,
  String title, {
  List<String> keys = const <String>[],
  List<String> secondaryKeys = const <String>[],
  String position = kLorePosAfterChar,
  int depth = 4,
  int priority = 3,
  bool constant = false,
  bool enabled = true,
  String? content,
}) =>
    LoreEntry(
      id: id,
      worldId: 'w1',
      title: title,
      content: content ?? '$title 的内容。',
      keys: keys,
      secondaryKeys: secondaryKeys,
      position: position,
      depth: depth,
      priority: priority,
      constant: constant,
      enabled: enabled,
    );

void main() {
  group('消息形状', () {
    test('system 前缀之后是标准 user/assistant 交替，玩家输入收尾', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        transcript: <Message>[
          messageOf(1, '我推开门。'),
          messageOf(2, '雨声更大了。', role: MessageRole.narrator),
          messageOf(3, '我说：走吧。'),
          messageOf(4, '林合看着你。', role: MessageRole.character, characterId: 'c1'),
        ],
        playerInput: '我点头。',
      ));
      expect(rolesOf(p).join(','), 'system,user,assistant,user,assistant,user',
          reason: '历史必须逐条还原成标准 role，这才是 prompt cache 与聊天 API 都能吃的形状');
      expect(p.messages[1].name, '沈默', reason: '玩家发言带 persona 名字，模型才知道谁在说');
      expect(p.messages[2].name, isNull, reason: '旁白没有场内名字');
      expect(p.messages[4].name, '林合', reason: '角色台词必须带说话人');
      expect(p.messages.last.name, '沈默');
      expect(p.messages.last.content.trimRight().endsWith('我点头。'), isTrue,
          reason: '本轮玩家输入是最后一条 user');
    });

    test('相邻同角色同说话人合并成一条', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        transcript: <Message>[
          messageOf(1, '第一段。', role: MessageRole.narrator),
          messageOf(2, '第二段。', role: MessageRole.narrator),
          messageOf(3, '我说一。'),
          messageOf(4, '我说二。'),
        ],
        playerInput: '我说三。',
      ));
      expect(rolesOf(p).join(','), 'system,assistant,user',
          reason: '连续旁白合并成一条 assistant，连续玩家发言合并成一条 user');
      expect(p.messages[1].content, '第一段。\n\n第二段。',
          reason: '合并是原样拼接，不能改写内容');
      expect(p.messages.last.content.endsWith('我说一。\n\n我说二。\n\n我说三。'), isTrue,
          reason: '最新输入接在合并后的玩家发言末尾');
      expect(allText(p).split('我说三。').length - 1, 1,
          reason: '本轮输入只能出现一次');
    });
  });

  group('静态前缀（prompt caching）', () {
    test('静态块合并成唯一一条 system，且 7 个 section 顺序固定', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        style: const StyleProfile(id: 'st1', name: '冷雨', narrativeStyle: '短句，冷。'),
        threadsDigest: '线索：第十二个人。',
        state: StoryState(<String, Object?>{'hp': 10}, revision: 3),
        lore: const <LoreEntry>[
          LoreEntry(
            id: 'l1',
            worldId: 'w1',
            title: '雾港',
            content: '每晚少一个人。',
            keys: <String>['雾港'],
            priority: 3,
          ),
        ],
        playerInput: '雾港怎么样？',
        transcript: <Message>[
          messageOf(1, '雨落在铁皮上。', role: MessageRole.narrator),
        ],
        now: DateTime(2026, 3, 4, 9, 5),
      ));
      expect(p.messages.where((PromptMessage m) => m.role == 'system').length, 1,
          reason: '静态块必须合并成一条，否则每个 section 都会打断缓存前缀');

      final String prefix = prefixOf(p);
      final List<String> order = <String>[
        '互动小说的叙述引擎', // guardrails
        '状态块', // outputContract
        '写作风格：冷雨', // styleGuide
        '# 世界观：雾港 1927', // worldFacts
        '# 当前世界状态（v3）', // stateSnapshot
        '[雾港]', // lorebook（after_char：紧跟状态、在叙事摘要之前）
        '线索：第十二个人。', // narrative
      ];
      int previous = -1;
      for (final String marker in order) {
        final int at = prefix.indexOf(marker);
        expect(at, isNonNegative, reason: '前缀里缺少 $marker');
        expect(at, greaterThan(previous),
            reason: '$marker 的顺序被打乱；固定顺序是缓存命中的前提');
        previous = at;
      }
      expect(allText(p).split('互动小说的叙述引擎').length - 1, 1,
          reason: '静态前缀只能出现一次');
    });

    test('换一个时钟不会改变前缀（时间只出现在尾部文本里）', () {
      CompileRequest build(DateTime now) => requestOf(
            state: StoryState(<String, Object?>{'hp': 10}, revision: 3),
            playerInput: '雾港怎么样？',
            now: now,
          );
      final String early = prefixOf(compiler.compile(build(DateTime(2026, 3, 4, 9, 5))));
      final String late = prefixOf(compiler.compile(build(DateTime(2026, 11, 24, 21, 15))));
      expect(late, early, reason: '前缀里出现时钟会让每一轮的缓存全部失效');
      expect(early.contains('09:05'), isFalse);
      expect(early.contains('2026-03-04'), isFalse);
    });
  });

  group('OOC 导演纸条', () {
    test('排在 playerInput 之后，作为独立 system，且不进入 transcript', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        transcript: <Message>[
          messageOf(1, '我推开门。'),
          messageOf(2, '林合抬头。', role: MessageRole.character, characterId: 'c1'),
        ],
        playerInput: '我说：走吧。',
        directorNote: '这一轮让她明显在撒谎。',
      ));
      final PromptMessage last = p.messages.last;
      expect(last.role, 'system', reason: '纸条是元指令，不是玩家台词');
      expect(last.content, contains('这一轮让她明显在撒谎。'));
      final PromptMessage beforeLast = p.messages[p.messages.length - 2];
      expect(beforeLast.role, 'user', reason: '纸条必须在玩家输入之后');
      expect(beforeLast.content.trimRight().endsWith('我说：走吧。'), isTrue,
          reason: '纸条不能挤掉玩家这一轮的输入');
      expect(allText(p).split('这一轮让她明显在撒谎。').length - 1, 1,
          reason: '纸条只注入一次');

      final TraceEntry ooc =
          p.trace.entries.firstWhere((TraceEntry e) => e.section == ContextSection.ooc);
      expect(ooc.decision, BlockDecision.kept, reason: '纸条优先级最高，永远不会被预算裁掉');
      expect(ooc.source, 'director');
      expect(ooc.tokens, greaterThan(0), reason: '纸条必须真实计入预算');
      expect(
        p.trace.entries.any((TraceEntry e) =>
            e.section == ContextSection.transcript && e.decision != BlockDecision.kept),
        isFalse,
        reason: '注入纸条不应改变转录的取舍',
      );
    });

    test('没有纸条时不产生 ooc 段', () {
      final CompiledPrompt p = compiler.compile(requestOf(playerInput: '嗯。'));
      expect(
        p.trace.entries.where((TraceEntry e) => e.section == ContextSection.ooc),
        isEmpty,
      );
      expect(p.messages.last.role, 'user',
          reason: '没有纸条时最后一条必须是玩家输入，适配器不会看到尾部 system');
    });
  });

  group('宏替换', () {
    test('六个内置宏、未知原样、大小写不敏感', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        personaOverride: personaDetailed,
        playerInput:
            '{{char}}|{{user}}|{{world}}|{{persona}}|{{time}}|{{date}}|{{nope}}|{{CHAR}}',
        activeSpeaker: castMember,
        now: DateTime(2026, 3, 4, 9, 5),
      ));
      expect(p.messages.last.content,
          '林合|沈默|雾港 1927|沉默的旁听者。|09:05|2026-03-04|{{nope}}|林合',
          reason: '未知宏必须原样保留，大小写不敏感的已知宏必须替换');
    });

    test('静态块与词条也做替换，转录正文保持原文', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        playerInput: '雾港今晚还会死人吗？',
        activeSpeaker: castMember,
        lore: const <LoreEntry>[
          LoreEntry(
            id: 'l1',
            worldId: 'w1',
            title: '雾港',
            content: '{{char}}在说谎。',
            keys: <String>['雾港'],
            priority: 3,
          ),
        ],
        transcript: <Message>[
          messageOf(1, '{{char}}说：别走。', role: MessageRole.narrator),
        ],
      ));
      expect(prefixOf(p), contains('林合在说谎。'),
          reason: '词条是模板文本，必须替换后注入');
      expect(allText(p), contains('{{char}}说：别走。'),
          reason: '历史消息是已发生的原文，替换它等于篡改记录');
    });

    test('没有 activeSpeaker 时 {{char}} 回退到叙述者名字', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        characters: <Character>[castMember, narratorCharacter],
        playerInput: '{{char}}说：雨停了。',
      ));
      expect(p.messages.last.content, contains('旁白者说：雨停了。'));
    });

    test('没有时间来源时 {{time}} / {{date}} 原样保留', () {
      final CompiledPrompt p = compiler.compile(requestOf(playerInput: '{{time}}|{{date}}'));
      expect(p.messages.last.content, contains('{{time}}|{{date}}'));
    });
  });

  group('预算不变式', () {
    test('任意预算下 playerInput 都完整保留且只出现一次', () {
      for (final int budget in <int>[200, 400, 1000]) {
        final CompiledPrompt p = compiler.compile(requestOf(
          story: storyOf(maxContextTokens: budget, reservedOutputTokens: 0),
          transcript: <Message>[
            messageOf(1, '雨' * 2000, role: MessageRole.narrator),
            messageOf(2, '我推开门。'),
          ],
          playerInput: '我的最新一句。',
          directorNote: '让她撒谎。',
        ));
        final PromptMessage lastUser =
            p.messages.lastWhere((PromptMessage m) => m.role == 'user');
        expect(lastUser.content.trimRight().endsWith('我的最新一句。'), isTrue,
            reason: 'budget=$budget 时玩家输入被裁剪了');
        expect(allText(p).split('我的最新一句。').length - 1, 1,
            reason: 'budget=$budget 时玩家输入重复出现');
        expect(p.messages.last.role, 'system',
            reason: 'budget=$budget 时纸条仍必须排在最后');
      }
    });

    test('预算按 maxContextTokens - reservedOutputTokens 计算，且有 200 下限', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        story: storyOf(maxContextTokens: 1000, reservedOutputTokens: 800),
        playerInput: '嗯。',
      ));
      expect(p.trace.budgetTokens, 1000);
      expect(p.trace.reservedOutputTokens, 800);

      final CompiledPrompt tiny = compiler.compile(requestOf(
        story: storyOf(maxContextTokens: 100, reservedOutputTokens: 900),
        playerInput: '嗯。',
      ));
      expect(tiny.messages, isNotEmpty, reason: '保留区大于上下文时不能产出空请求');
      expect(tiny.messages.last.content, contains('嗯。'),
          reason: '预算下限也优先保证玩家输入');
    });
  });

  group('兼容性', () {
    test('lib/core/context 保持纯 Dart，不 import Flutter', () {
      for (final String path in <String>[
        'lib/core/context/context_compiler.dart',
        'lib/core/context/macros.dart',
        'lib/core/context/lorebook.dart',
        'lib/core/context/state_view.dart',
      ]) {
        final String source = File(path).readAsStringSync();
        expect(source.contains('package:flutter/'), isFalse, reason: '$path 引入了 Flutter');
        expect(source.contains('dart:ui'), isFalse, reason: '$path 引入了 dart:ui');
      }
    });

    test('trace、estimatedTokens 与 preview 的契约保持可用', () {
      final CompiledPrompt p = compiler.compile(requestOf());
      expect(p.estimatedTokens, greaterThan(0));
      final String preview = p.preview();
      expect(preview, contains('──── SYSTEM ────'));
      expect(preview, contains('──── USER (沈默) ────'),
          reason: '预览面板靠 role 标题渲染，格式不能变');

      final Map<String, Object?> json = p.trace.toJson();
      expect(json['usedTokens'], p.trace.usedTokens);
      expect(p.trace.summarize(), contains('user input'),
          reason: '"为什么发送"面板按 section 标签分组');
    });
  });

  group('lorebook v2 落位', () {
    test('lore 按 position 插入前缀，at_depth 不进前缀', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        playerInput: '雾港还在下雨。',
        extraSystemNotes: const <String>['旁白保持克制。'],
        lore: <LoreEntry>[
          loreOf('a', '世界边角', keys: <String>['雾港'], position: kLorePosBeforeChar),
          loreOf('b', '人物边角', keys: <String>['雾港'], position: kLorePosAfterChar),
          loreOf('c', '注前', keys: <String>['雾港'], position: kLorePosBeforeAuthorsNote),
          loreOf('d', '注后', keys: <String>['雾港'], position: kLorePosAfterAuthorsNote),
          loreOf('e', '深处', keys: <String>['雾港'], position: kLorePosAtDepth, depth: 1),
        ],
      ));
      final String prefix = prefixOf(p);
      expect(prefix.indexOf('[世界边角]'),
          greaterThan(prefix.indexOf('# 世界观：雾港 1927')),
          reason: 'before_char 必须紧跟世界观与角色卡');
      expect(prefix.indexOf('[人物边角]'), greaterThan(prefix.indexOf('[世界边角]')));
      expect(prefix.indexOf('[注前]'), lessThan(prefix.indexOf('旁白保持克制。')),
          reason: 'before_authors_note 必须紧贴在作者注之前');
      expect(prefix.indexOf('[注后]'), greaterThan(prefix.indexOf('旁白保持克制。')),
          reason: 'after_authors_note 必须紧贴在作者注之后');
      expect(prefix.contains('[深处]'), isFalse, reason: 'at_depth 不是静态前缀的一部分');
      expect(
        p.messages.any((PromptMessage m) => m.role == 'system' && m.content.contains('[深处]')),
        isTrue,
        reason: 'at_depth 必须作为独立 system 消息进入转录区',
      );
    });

    test('at_depth 作为独立 system 插在倒数第 N 条之前', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        transcript: <Message>[
          messageOf(1, '一。'),
          messageOf(2, '二。', role: MessageRole.narrator),
          messageOf(3, '三。', role: MessageRole.narrator),
        ],
        playerInput: '四。',
        lore: <LoreEntry>[
          loreOf('e', '深处', keys: <String>['一'], position: kLorePosAtDepth, depth: 1),
        ],
      ));
      // 合并后转录为 user 一 / assistant 二+三，depth=1 落在转录最后一条之前，
      // 玩家输入依旧收尾。
      expect(
        p.messages.map((PromptMessage m) => m.role).toList(),
        <String>['system', 'user', 'system', 'assistant', 'user'],
        reason: '深度按转录条数往回数，玩家输入始终是最后一条',
      );
      expect(p.messages[2].content, contains('[深处]'));
      expect(p.messages[4].content.trimRight().endsWith('四。'), isTrue,
          reason: 'depth 词条不能把玩家输入挤出最后一条');
    });

    test('at_depth 深度超过转录长度时落在转录之后、玩家输入之前', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        transcript: <Message>[messageOf(1, '一。')],
        playerInput: '二。',
        lore: <LoreEntry>[
          loreOf('e', '深处', keys: <String>['一'], position: kLorePosAtDepth, depth: 9),
        ],
      ));
      final PromptMessage last = p.messages.last;
      expect(last.role, 'user');
      expect(last.content.trimRight().endsWith('二。'), isTrue);
      expect(p.messages[p.messages.length - 2].role, 'system');
      expect(p.messages[p.messages.length - 2].content, contains('[深处]'),
          reason: '落位不能跑到转录最前面去');
    });

    test('同一槽位按 priority 从高到低排列', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        playerInput: '雾港。',
        lore: <LoreEntry>[
          loreOf('low', '次要', keys: <String>['雾港'], priority: 3, position: kLorePosBeforeChar),
          loreOf('high', '重要', keys: <String>['雾港'], priority: 6, position: kLorePosBeforeChar),
        ],
      ));
      final String prefix = prefixOf(p);
      expect(prefix.indexOf('[重要]'), lessThan(prefix.indexOf('[次要]')));
    });

    test('没有触发词的词条只有 constant 才会进入', () {
      final CompiledPrompt plain =
          compiler.compile(requestOf(lore: <LoreEntry>[loreOf('x', '无触发词')]));
      expect(allText(plain), isNot(contains('[无触发词]')));
      final CompiledPrompt always = compiler
          .compile(requestOf(lore: <LoreEntry>[loreOf('x', '无触发词', constant: true)]));
      expect(prefixOf(always), contains('[无触发词]'));
    });
  });

  group('状态面板与宏', () {
    test('stateSnapshot 按场景/角色/物品/其它分组，保留可 patch 的路径', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        state: StoryState(<String, Object?>{
          'scene': <String, Object?>{'weather': '雨', 'time': '夜'},
          'characters': <String, Object?>{
            '林合': <String, Object?>{'mood': '警惕'},
          },
          'inventory': <String, Object?>{
            'items': <Object?>['伞', '灯'],
          },
          'hp': 10,
        }, revision: 7),
      ));
      final String prefix = prefixOf(p);
      expect(prefix, contains('# 当前世界状态（v7）'));
      expect(prefix, contains('## 场景'));
      expect(prefix, contains('- scene.weather: 雨'));
      expect(prefix, contains('## 角色'));
      expect(prefix, contains('- characters.林合.mood: 警惕'),
          reason: '路径是模型做 patch 时要回写的地址，不能换成展示名');
      expect(prefix, contains('## 物品与事件'));
      expect(prefix, contains('- inventory.items: 伞、灯'));
      expect(prefix, contains('## 其它'));
      expect(prefix, contains('- hp: 10'));
    });

    test('lore 与 state 文本也走宏替换', () {
      final CompiledPrompt p = compiler.compile(requestOf(
        activeSpeaker: castMember,
        playerInput: '雾港怎么样？',
        state: StoryState(<String, Object?>{
          'characters': <String, Object?>{
            '{{char}}': <String, Object?>{'mood': '冷'},
          },
        }, revision: 1),
        lore: <LoreEntry>[
          loreOf('m', '密约', keys: <String>['雾港'], content: '{{char}}不会承认。'),
        ],
      ));
      final String prefix = prefixOf(p);
      expect(prefix, contains('林合不会承认。'), reason: '词条正文是模板');
      expect(prefix, contains('characters.林合.mood'), reason: '状态路径也要展开宏');
    });

    test('now 只改变 {{time}}/{{date}}，前缀字节不变', () {
      CompiledPrompt build(DateTime now) =>
          compiler.compile(requestOf(playerInput: '{{time}}|{{date}}', now: now));
      final CompiledPrompt early = build(DateTime(2026, 3, 4, 9, 5));
      final CompiledPrompt late = build(DateTime(2026, 11, 24, 21, 15));
      expect(early.messages.last.content, '09:05|2026-03-04');
      expect(late.messages.last.content, '21:15|2026-11-24');
      expect(prefixOf(late), prefixOf(early), reason: '时钟不得泄漏进缓存前缀');
    });
  });
}
