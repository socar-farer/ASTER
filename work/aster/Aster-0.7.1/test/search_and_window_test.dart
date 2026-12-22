// 不变式：消息搜索只返回本故事未删除的命中、按时间序（seq 升序）返回，且短词
// （中文两字词）与 LIKE 通配符都必须按字面量处理；分页阅读（pageBefore/around）
// 必须不重不漏地覆盖目标区间——搜索丢结果或翻页吞消息都会让用户以为剧情被吞了。
import 'package:aster_rp/app/seed.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/messages_dao.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:test/test.dart';

final DateTime _t0 = DateTime.utc(2026, 3, 1, 18);

String _contentFor(int seq) {
  return switch (seq) {
    5 => '雾里能看见码头边的灯在晃',
    12 => '码头边有个人',
    30 => '码头边的水很冷，他把手缩回袖子里',
    7 => 'he said "hi" and left there',
    _ => (seq.isEven ? '雨声 $seq' : 'step $seq'),
  };
}

void main() {
  late AppDatabase db;
  late AppRuntime rt;
  late Story story;
  late String branchId;

  setUp(() async {
    db = AppDatabase.inMemory();
    rt = AppRuntime.fromDatabase(db, secrets: MemorySecretStore());
    await seedIfEmpty(rt);
    story = rt.stories.recent(limit: 1).first;
    branchId = story.activeBranchId!;
    for (int seq = 1; seq <= 30; seq++) {
      rt.messages.insert(Message(
        id: 'msg_$seq',
        storyId: story.id,
        branchId: branchId,
        seq: seq,
        role: seq.isEven ? MessageRole.user : MessageRole.narrator,
        content: _contentFor(seq),
        createdAt: _t0.add(Duration(minutes: seq)),
      ));
    }
  });

  tearDown(() async {
    await rt.close();
  });

  void insertAt(int seq, String content) {
    rt.messages.insert(Message(
      id: 'extra_$seq',
      storyId: story.id,
      branchId: branchId,
      seq: seq,
      role: MessageRole.user,
      content: content,
      createdAt: _t0.add(Duration(minutes: seq)),
    ));
  }

  List<int> seqs(List<Map<String, Object?>> rows) {
    return rows.map((Map<String, Object?> r) => r['seq']! as int).toList();
  }

  test('两字中文词走 LIKE 回退：命中且按 seq 升序，limit 生效', () {
    // 中文最常见的词是两个字，而 trigram 分词器只索引 >=3 字符的串；
    // 若这里返回空，中文搜索等于不可用（BUG C 回归测试）。
    final List<Map<String, Object?>> hits = rt.messages.search(story.id, '码头');
    expect(seqs(hits), <int>[5, 12, 30],
        reason: '「码头」必须命中三条含该词的消息，并按时间正序返回');

    final List<Map<String, Object?>> limited =
        rt.messages.search(story.id, '码头', limit: 2);
    expect(seqs(limited), <int>[5, 12],
        reason: 'limit 必须按 seq 升序截断，否则会跳过早期剧情');
    expect(seqs(hits).length, hits.length,
        reason: '同一消息不能被结果放大成多条，否则列表会出现重复卡片');

    final String branchName = rt.stories.branchById(branchId)!.name;
    for (final Map<String, Object?> row in hits) {
      expect(row['branch_name'], branchName,
          reason: '短词走 LIKE 分支也必须 JOIN branches 带出真实分支名，否则搜索面板标题显示成「 · #12」');
    }
  });

  test('三字以上中文词走 FTS：命中且同样按 seq 升序（不是相关度）', () {
    final List<int> got = seqs(rt.messages.search(story.id, '码头边'));
    expect(got, <int>[5, 12, 30],
        reason: '搜索是「按时间阅读」的入口，必须按 seq 升序而不是 rank 顺序');
    expect(seqs(rt.messages.search(story.id, '码头边', limit: 2)), <int>[5, 12],
        reason: 'limit 只能在升序序列上截断');
  });

  test('多个词之间是 AND：必须同一条消息里都出现', () {
    final List<int> got = seqs(rt.messages.search(story.id, '码头 灯'));
    expect(got, <int>[5],
        reason: '「码头」和「灯」只有第 5 条同时出现，AND 语义不能退化成 OR');
  });

  test('长短词混合（2 字 + 4 字）走 LIKE 也要按 AND 命中', () {
    insertAt(101, '码头 said 你好');
    final List<int> got = seqs(rt.messages.search(story.id, '码头 said'));
    expect(got, <int>[101],
        reason: '混合词必须回退到 LIKE 并逐词 AND；命中第 5 条或第 7 条说明退化成 OR 或读错词');
    expect(got, isNot(contains(7)),
        reason: '只含 said 不含码头的消息不能混进结果');
  });

  test('LIKE 通配符按字面量处理：% 和 _ 不能当通配符', () {
    insertAt(31, '进度 50% 完成');
    insertAt(32, 'a_b 不是通配');
    insertAt(33, 'axb 无关内容');

    expect(seqs(rt.messages.search(story.id, '%')), <int>[31],
        reason: '搜 % 应只命中真的含 % 的消息；未转义时 LIKE 的 %% 会命中全部消息');
    expect(seqs(rt.messages.search(story.id, 'a_b')), <int>[32],
        reason: '搜 a_b 不能把 _ 当任意字符，否则会误命中「axb」');
  });

  test('带双引号/单引号的搜索串不注入、不抛异常，操作符不能突破过滤', () {
    final List<int> quoted = seqs(rt.messages.search(story.id, '"码头边"'));
    expect(quoted, <int>[5, 12, 30],
        reason: '双引号应被剥掉后正常查询，而不是把整串当成字面量注入 FTS 语法');

    final List<Map<String, Object?>> apostrophe =
        rt.messages.search(story.id, "it's step");
    expect(apostrophe, isA<List<Map<String, Object?>>>(),
        reason: '单引号属于普通字符，查询不能抛 FTS 语法错误');

    final List<int> injected = seqs(rt.messages.search(story.id, '码头边* OR deleted:1'));
    expect(injected.where((int s) => s > 30), isEmpty,
        reason: 'FTS 操作符不能突破 deleted=0 与本故事过滤，否则会泄露已删内容');
  });

  test('空白查询直接返回空，不抛错也不返回全表', () {
    expect(rt.messages.search(story.id, ''), isEmpty,
        reason: '空串搜索必须返回空；返回全表会让搜索面板一打开就卡死');
    expect(rt.messages.search(story.id, '   \t '), isEmpty,
        reason: '纯空白同样视为空查询');
  });

  test('around 以目标 seq 为中心，半径内消息齐全且按 seq 升序', () {
    final List<Message> window = rt.messages.around(branchId: branchId, seq: 12, radius: 8);
    final List<int> got = window.map((Message m) => m.seq).toList();

    expect(got, List<int>.generate(17, (int i) => i + 4),
        reason: 'seq 12±8 应得到 4..20 共 17 条且严格升序');
    expect(got.first, 4, reason: '窗口首条应是 12-8');
    expect(got.last, 20, reason: '窗口末条应是 12+8');
    expect(got.contains(12), isTrue, reason: '窗口必须包含目标消息本身');
    expect(got.length, lessThanOrEqualTo(17), reason: '半径 8 的窗口不得超过 17 条');
  });

  test('around 在故事首尾自动截断，不越界不吞消息', () {
    final List<int> head =
        rt.messages.around(branchId: branchId, seq: 3, radius: 8).map((Message m) => m.seq).toList();
    expect(head, List<int>.generate(11, (int i) => i + 1),
        reason: 'seq 3 往前只有 1、2，窗口应截断为 1..11');

    final List<int> tail =
        rt.messages.around(branchId: branchId, seq: 30, radius: 8).map((Message m) => m.seq).toList();
    expect(tail, List<int>.generate(9, (int i) => i + 22),
        reason: 'seq 30 往后没有消息，窗口应截断为 22..30');
  });

  test('pageBefore 连续三页 keyset 分页不重不漏，hasMore 只在末页为 false', () {
    final MessagePage page1 = rt.messages.pageBefore(branchId: branchId, limit: 10);
    final MessagePage page2 = rt.messages.pageBefore(
        branchId: branchId, beforeSeq: page1.messages.last.seq, limit: 10);
    final MessagePage page3 = rt.messages.pageBefore(
        branchId: branchId, beforeSeq: page2.messages.last.seq, limit: 10);

    expect(page1.messages, hasLength(10), reason: '每页应取满 10 条');
    expect(page1.hasMore, isTrue, reason: '第一页之后还有 20 条，hasMore 必须为 true');
    expect(page2.hasMore, isTrue, reason: '第二页之后还有 10 条，hasMore 必须为 true');
    expect(page3.hasMore, isFalse, reason: '第三页已到最旧，hasMore 必须为 false');

    final List<int> all = <int>[
      ...page1.messages.map((Message m) => m.seq),
      ...page2.messages.map((Message m) => m.seq),
      ...page3.messages.map((Message m) => m.seq),
    ];
    expect(all, hasLength(30), reason: '三页拼起来必须正好 30 条，重复意味着丢边界');
    expect(all.toSet(), hasLength(30), reason: 'keyset 分页不能重复返回同一条消息');
    expect(all.toSet(), containsAll(<int>[for (int i = 1; i <= 30; i++) i]),
        reason: '30 条消息一条都不能漏');
    expect(all.first, 30, reason: 'pageBefore 是「往前翻」，首条应是最新的 30');
    expect(all.last, 1, reason: '翻到底最后一条应是最旧的 1');
  });
}
