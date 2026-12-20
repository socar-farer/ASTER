// 不变式：群聊调度器只能在「真人可发言角色」里选人——旁白/归档角色永不发言，
// 玩家点名的人必须拿到最高分，且上一位发言者不会被连续点名两次（_avoidImmediateRepeat）。
import 'package:aster_rp/core/domain/common.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/services/group_chat.dart';
import 'package:test/test.dart';

final DateTime _t0 = DateTime.utc(2026, 1, 1, 20);

Character _actor(
  String id,
  String name, {
  int order = 0,
  bool narrator = false,
  EntityStatus status = EntityStatus.active,
  List<String> goals = const <String>[],
}) {
  return Character(
    id: id,
    worldId: 'w1',
    name: name,
    sortOrder: order,
    isNarrator: narrator,
    status: status,
    goals: goals,
  );
}

Message _said(int seq, Character who, [String text = '……']) {
  return Message(
    id: 'm_$seq',
    storyId: 's1',
    branchId: 'b1',
    seq: seq,
    role: MessageRole.character,
    content: text,
    characterId: who.id,
    createdAt: _t0.add(Duration(seconds: seq)),
  );
}

void main() {
  final Character a = _actor('a', '老周', order: 1);
  final Character b = _actor('b', '林合', order: 2);
  final Character c = _actor('c', '阿鸢', order: 3);
  final List<Character> cast = <Character>[a, b, c];
  final GroupChatScheduler scheduler = GroupChatScheduler();

  test('玩家点名林合时，林合分数最高且上一位发言者老周不排第一', () {
    final List<Message> recent = <Message>[
      _said(1, c, '我先把灯点上。'),
      _said(2, b, '雨好像小了些。'),
      _said(3, a, '别急，再等等。'),
    ];

    final SpeakerPlan plan = scheduler.plan(
      cast: cast,
      recent: recent,
      playerInput: '林合，你怎么看？',
    );

    expect(plan.scores[b.id]!, greaterThan(plan.scores[c.id]!),
        reason: '被点名的林合应压过从未发言的阿鸢：提名权重必须生效');
    expect(plan.scores[b.id]!, greaterThan(plan.scores[a.id]!),
        reason: '被点名的林合应比刚说完话的老周分数高');
    expect(plan.speakers.first.id, b.id,
        reason: '分数最高者应排在首位发言');
    expect(plan.speakers.first.id, isNot(a.id),
        reason: '刚说完话的老周不能被连续点名为主发言者');
    expect(plan.notes.first, contains('老周'),
        reason: 'notes 首行应记录上一位发言者，便于排查调度结果');
  });

  test('上一位发言者分数仍最高时，调度器把他换到第二位（_avoidImmediateRepeat）', () {
    // 12 条窗口内消息：林合与阿鸢频繁说话（近期惩罚吃满），老周最后开口，
    // 但玩家只点名老周 → 老周分数第一；调度器必须把他从首位挪开。
    final List<Message> recent = <Message>[
      _said(1, c),
      _said(2, b),
      _said(3, c),
      _said(4, b),
      _said(5, c),
      _said(6, b),
      _said(7, c),
      _said(8, b),
      _said(9, c),
      _said(10, b),
      _said(11, c),
      _said(12, a),
    ];

    final SpeakerPlan plan = scheduler.plan(
      cast: cast,
      recent: recent,
      playerInput: '老周，你说说看。',
    );

    expect(plan.scores[a.id]!, greaterThan(plan.scores[b.id]!),
        reason: '前置条件：老周靠提名加成拿到最高分，才谈得上被交换');
    expect(plan.speakers.length, 3,
        reason: '池内 3 人都可发言时本拍应排满 3 人（budget=min(3,4)）');
    expect(plan.speakers.first.id, b.id,
        reason: '原首位是刚发言的老周，交换后首位应变成第二名林合');
    expect(plan.speakers[1].id, a.id,
        reason: '老周不能被挤出名单，只能被挤到第二位');
  });

  test('旁白角色与归档角色永远不进群聊池，也不参与打分', () {
    final Character narrator = _actor('n', '旁白', narrator: true);
    final Character archived = _actor('x', '旧人', status: EntityStatus.archived);
    final SpeakerPlan plan = scheduler.plan(
      cast: <Character>[a, b, c, narrator, archived],
      recent: <Message>[_said(1, a)],
      playerInput: '旁白，旧人，你们说说？',
    );

    final Set<String> picked = plan.speakers.map((Character e) => e.id).toSet();
    expect(picked.contains(narrator.id), isFalse,
        reason: '旁白不参与群聊，否则会出现「旁白自己对话」的荒谬演出');
    expect(picked.contains(archived.id), isFalse,
        reason: '已归档角色不应被调度，否则会复活已退场的角色');
    expect(plan.scores.containsKey(narrator.id), isFalse,
        reason: '被过滤的角色不应出现在分数表里，方便 UI 只展示候选');
    expect(plan.scores.containsKey(archived.id), isFalse,
        reason: '被过滤的角色不应出现在分数表里');
  });

  test('maxSpeakers 受 hardMaxSpeakers 夹取：传 99 只取 4 个，传 1 只取 1 个', () {
    final List<Character> six = <Character>[
      for (int i = 0; i < 6; i++) _actor('p$i', '角色$i', order: i),
    ];

    final SpeakerPlan capped = scheduler.plan(
      cast: six,
      recent: const <Message>[],
      playerInput: '',
      maxSpeakers: 99,
    );
    expect(capped.speakers.length, 4,
        reason: 'hardMaxSpeakers=4 是硬上限，调用方传 99 也只能有 4 人同拍发言');

    final SpeakerPlan single = scheduler.plan(
      cast: six,
      recent: const <Message>[],
      playerInput: '',
      maxSpeakers: 1,
    );
    expect(single.speakers.length, 1,
        reason: 'maxSpeakers=1 时必须正好一人发言，否则单人场景会变成群口相声');
  });

  test('空 cast 不抛异常，返回 isEmpty 且给出说明', () {
    final SpeakerPlan plan = scheduler.plan(
      cast: const <Character>[],
      recent: const <Message>[],
      playerInput: '有人吗？',
    );

    expect(plan.isEmpty, isTrue, reason: '没有可发言角色时计划必须为空');
    expect(plan.speakers, isEmpty, reason: '空 cast 不能凭空造出发言者');
    expect(plan.notes.join('\n'), contains('没有可发言的角色'),
        reason: '空计划要留下可读原因，UI 才能提示用户');
  });

  test('空 recent 但有 cast 时不抛异常，按 sortOrder 兜底选人', () {
    // 注意：空 recent 并不会让 plan.isEmpty==true（与 lead 的描述不同），
    // 源码注释写明这是「冷启动先让排序靠前的人开口」，此处按实际行为钉住。
    final SpeakerPlan plan = scheduler.plan(
      cast: cast,
      recent: const <Message>[],
      playerInput: '',
    );

    expect(plan.isEmpty, isFalse,
        reason: '有可发言角色时冷启动也应能开口，空计划会让群聊永远不启动');
    expect(plan.speakers.length, 3,
        reason: '没有近期消息时各人分数相同，应按 sortOrder 排满本拍 3 人');
    expect(plan.speakers.map((Character e) => e.id).toList(),
        <String>[a.id, b.id, c.id],
        reason: '同分时按 sortOrder 升序，保证调度结果确定');
  });
}
