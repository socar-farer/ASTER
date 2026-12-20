// 保护不变式：token 估算对长度与文字种类单调（预算决策才可信）、截断只保留尾部
// 且不超预算；id 全局唯一且带前缀；keyset 分页在 5 万条数据上也必须不重不漏、
// seq 严格递减（翻页不能靠 OFFSET 漂移）。
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/ids.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/messages_dao.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/text/token_estimator.dart';
import 'package:aster_rp/data/secrets.dart';

final DateTime t0 = DateTime.utc(2026, 1, 1, 12);
const TokenEstimator estimator = TokenEstimator();

Message messageOf(int seq, {String branchId = 'b1'}) => Message(
      id: 'm$seq',
      storyId: 's1',
      branchId: branchId,
      seq: seq,
      role: MessageRole.narrator,
      content: '第 $seq 段。',
      createdAt: t0,
    );

AppRuntime newRuntime(AppDatabase db) {
  int n = 0;
  return AppRuntime.fromDatabase(
    db,
    clock: FixedClock(t0),
    secrets: MemorySecretStore(),
    newId: () => 'id${n++}',
  );
}

void seedStory(AppRuntime rt, {String branchId = 'b1'}) {
  rt.worlds.upsert(World(
    id: 'w1',
    title: 'W',
    premise: '',
    setting: '',
    rules: '',
    tone: '',
    createdAt: t0,
    updatedAt: t0,
  ));
  rt.stories.create(
    Story(
      id: 's1',
      worldId: 'w1',
      title: 'S',
      personaId: 'p1',
      activeBranchId: branchId,
      createdAt: t0,
      updatedAt: t0,
    ),
    Branch(id: branchId, storyId: 's1', name: '主线', isMain: true, createdAt: t0),
  );
}

/// 一直翻到没有数据为止，返回所有 seq（newest-first 拼接）。
List<int> pageThrough(MessageDao dao, {String branchId = 'b1', int limit = 40}) {
  final List<int> seqs = <int>[];
  int? before;
  while (true) {
    final MessagePage page = dao.pageBefore(branchId: branchId, beforeSeq: before, limit: limit);
    if (page.messages.isEmpty) break;
    seqs.addAll(page.messages.map((Message m) => m.seq));
    before = page.messages.last.seq;
    if (!page.hasMore) break;
  }
  return seqs;
}

void main() {
  group('TokenEstimator', () {
    test('空文本与 null 都是 0', () {
      expect(estimator.estimate(null), 0, reason: 'null 不应产生 token');
      expect(estimator.estimate(''), 0, reason: '空串不应产生 token');
    });

    test('对长度单调递增（CJK 与 Latin）', () {
      expect(estimator.estimate('雨' * 10), greaterThan(estimator.estimate('雨' * 5)),
          reason: '更长的中文必须估算出更多 token');
      expect(estimator.estimate('word ' * 40), greaterThan(estimator.estimate('word ' * 10)),
          reason: '更长的拉丁文本必须估算出更多 token');
    });

    test('同等字符数下 CJK 比 Latin 更贵', () {
      expect(estimator.estimate('雨' * 20), greaterThan(estimator.estimate('a' * 20)),
          reason: '一个汉字信息量远大于一个拉丁字母，逐字符同价会让中文预算崩掉');
    });

    test('estimateMessage 至少包含内容本身的估算（含角色开销）', () {
      final String content = '我推开门，雨声灌了进来。';
      expect(estimator.estimateMessage(role: 'user', content: content),
          greaterThanOrEqualTo(estimator.estimate(content)),
          reason: '消息级估算必须包含每条消息的固定协议开销');
      expect(estimator.estimateAll(<String>[content, content]),
          greaterThan(estimator.estimate(content)),
          reason: '多段文本之和必须大于单段，预算才不会被低估');
    });

    test('truncateTail 只保留尾部且在预算内', () {
      final String text = 'START${'x' * 2000}END';
      final String cut = estimator.truncateTail(text, 100);
      expect(cut.length, lessThan(text.length), reason: '超预算文本必须被缩短');
      expect(cut.endsWith('END'), isTrue, reason: '截断必须保留最新（尾部）内容');
      expect(cut.contains('START'), isFalse, reason: '截断必须丢掉最旧（头部）内容');
      expect(estimator.estimate(cut), lessThanOrEqualTo(100),
          reason: '截断结果不得超过给定预算，否则裁剪无意义');
    });

    test('truncateTail 对预算内文本原样返回、对 0 预算返回空', () {
      expect(estimator.truncateTail('短句', 100), '短句',
          reason: '未超预算时不应插入截断标记');
      expect(estimator.truncateTail('任意文本', 0), '',
          reason: '预算为 0 时只能返回空，不能再塞标记');
    });
  });

  group('ids', () {
    test('newId 带前缀且全局唯一', () {
      final Set<String> seen = <String>{};
      for (int i = 0; i < 2000; i += 1) {
        final String id = newId('msg');
        expect(id.startsWith('msg_'), isTrue, reason: '前缀必须原样出现在 id 开头');
        expect(seen.add(id), isTrue, reason: '第 $i 个 id 发生碰撞，说明随机源不足');
      }
      expect(newId().length, 26, reason: '无前缀 id 应是 10 位时间戳 + 16 位随机字符');
    });
  });

  group('MessageDao.pageBefore keyset 分页', () {
    late AppDatabase db;
    late AppRuntime rt;

    setUp(() {
      db = AppDatabase.inMemory();
      rt = newRuntime(db);
      seedStory(rt);
    });

    tearDown(() async {
      await rt.close();
    });

    test('120 条消息每页 40 条：三页翻完，不重不漏且 seq 递减', () {
      rt.messages.insertAll(<Message>[
        for (int i = 1; i <= 120; i += 1) messageOf(i),
      ]);

      final MessagePage first = rt.messages.pageBefore(branchId: 'b1', limit: 40);
      expect(first.messages.length, 40, reason: '第一页应满 40 条');
      expect(first.hasMore, isTrue, reason: '还有更旧的消息，hasMore 必须为 true');
      expect(first.messages.first.seq, 120, reason: '第一页应从最新一条开始');
      expect(first.messages.last.seq, 81, reason: '第一页应覆盖 120..81');

      final List<int> all = pageThrough(rt.messages);
      expect(all.length, 120, reason: '翻到底必须恰好拿到 120 条，不能重复或遗漏');
      expect(all.toSet().length, 120, reason: 'seq 不得重复');
      expect(all, orderedEquals(<int>[for (int i = 120; i >= 1; i -= 1) i]),
          reason: '整体顺序必须是 seq 严格递减');
    });

    test('hasMore 在最后一页为 false', () {
      rt.messages.insertAll(<Message>[for (int i = 1; i <= 40; i += 1) messageOf(i)]);
      final MessagePage page = rt.messages.pageBefore(branchId: 'b1', limit: 40);
      expect(page.messages.length, 40, reason: '恰好 40 条应一次取完');
      expect(page.hasMore, isFalse, reason: '没有更旧的消息时 hasMore 必须为 false');
    });

    test('beforeSeq 是排他边界（不会重复返回上一页最后一条）', () {
      rt.messages.insertAll(<Message>[for (int i = 1; i <= 10; i += 1) messageOf(i)]);
      final MessagePage first = rt.messages.pageBefore(branchId: 'b1', limit: 4);
      expect(first.messages.map((Message m) => m.seq).toList(), <int>[10, 9, 8, 7],
          reason: '第一页应是 10..7');
      final MessagePage second =
          rt.messages.pageBefore(branchId: 'b1', beforeSeq: first.messages.last.seq, limit: 4);
      expect(second.messages.map((Message m) => m.seq).toList(), <int>[6, 5, 4, 3],
          reason: '第二页必须从 6 开始，不能重复 7');
    });

    test('5 万条消息 1250 页翻到底：不重不漏、seq 严格递减，随机抽 30 页校验', () async {
      const int total = 50000;
      const int pageSize = 40;
      // 只对「翻页」计时：批量灌数据是一次性固定成本，且与并发跑其他测试文件时的
      // 磁盘竞争强相关，用它判断分页算法是否退化会误报。
      final Stopwatch seedWatch = Stopwatch()..start();

      rt.messages.insertAll(<Message>[
        for (int i = 1; i <= total; i += 1) messageOf(i),
      ]);
      seedWatch.stop();
      final Stopwatch watch = Stopwatch()..start();

      final List<int> all = <int>[];
      int? before;
      int pages = 0;
      while (true) {
        final MessagePage page =
            rt.messages.pageBefore(branchId: 'b1', beforeSeq: before, limit: pageSize);
        if (page.messages.isEmpty) break;
        all.addAll(page.messages.map((Message m) => m.seq));
        before = page.messages.last.seq;
        pages += 1;
        if (!page.hasMore) break;
      }

      expect(pages, total ~/ pageSize, reason: '每页 40 条时应恰好 1250 页');
      expect(all.length, total, reason: '翻完必须恰好 5 万条，一页都不能丢');
      expect(all.toSet().length, total, reason: 'seq 不得重复，否则某页被重复返回了');
      expect(all.first, total, reason: '第一条应是最新消息');
      expect(all.last, 1, reason: '最后一条应是最旧消息');
      for (int i = 1; i < all.length; i += 1) {
        if (all[i] >= all[i - 1]) {
          fail('第 $i 条 seq=${all[i]} 未严格小于前一条 ${all[i - 1]}，分页顺序被破坏');
        }
      }

      // 随机抽 30 页，重新走一次 SQL，确认任意一页都是连续且正确的 40 条。
      final math.Random random = math.Random(42);
      for (int sample = 0; sample < 30; sample += 1) {
        final int pageIndex = random.nextInt(pages);
        final int top = total - pageIndex * pageSize;
        final MessagePage page = rt.messages.pageBefore(
          branchId: 'b1',
          beforeSeq: top + 1,
          limit: pageSize,
        );
        expect(page.messages.first.seq, top,
            reason: '第 $pageIndex 页的首条应是 $top');
        expect(page.messages.last.seq, top - pageSize + 1,
            reason: '第 $pageIndex 页的末条应是 ${top - pageSize + 1}');
        expect(page.messages.length, pageSize, reason: '第 $pageIndex 页应为满页');
        expect(page.hasMore, pageIndex < pages - 1,
            reason: '第 $pageIndex 页的 hasMore 与实际剩余页数不符');
      }

      watch.stop();
      expect(watch.elapsed, lessThan(const Duration(seconds: 30)),
          reason: '分页必须保持可交互性能：1250 页 keyset 查询不能超过 30 秒'
              '（翻页 ${watch.elapsedMilliseconds}ms，灌数据 ${seedWatch.elapsedMilliseconds}ms）');
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  test('AppDatabase.open 到不存在的文件路径能建库建表（真机首次启动回归）', () {
    final Directory dir = Directory.systemTemp.createTempSync('aster_db_open_');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // 清理失败不影响断言结果。
      }
    });
    final String path = '${dir.path}${Platform.pathSeparator}fresh.db';
    expect(File(path).existsSync(), isFalse,
        reason: '前置：目标文件必须尚不存在，才能覆盖「真机首次启动」场景');

    final AppDatabase db = AppDatabase.open(path);
    addTearDown(db.close);

    expect(File(path).existsSync(), isTrue,
        reason: 'open 必须以 readWriteCreate 模式打开；用 readWrite 时首次启动会报 '
            'unable to open database file（已修复的崩溃）');
    expect(db.schemaVersion, greaterThanOrEqualTo(1),
        reason: '新建的库必须跑完迁移写入 user_version');
    expect(
      db.scalarInt(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'messages'",
      ),
      1,
      reason: '迁移必须真的建出 messages 表，而不是打开一个空文件',
    );

    db.setMeta('smoke', 'ok');
    expect(db.meta('smoke'), 'ok', reason: '新建的库必须可读写，骨架功能才可用');
  });
}
