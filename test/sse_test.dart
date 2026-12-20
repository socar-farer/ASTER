// 保护不变式：SSE 事件只按"空行"成帧，跨 chunk 的行必须拼回完整一行再解析，
// 因此任意网络切分都不会改变事件内容，也不会把一行 data 撕成两个事件。
import 'package:test/test.dart';

import 'package:aster_rp/core/text/sse.dart';

void main() {
  group('SseDecoder 分帧', () {
    test('一个完整事件在一个 chunk 内到达', () {
      final SseDecoder d = SseDecoder();
      final List<SseEvent> events = d.add('data: hello\n\n');
      expect(events.length, 1, reason: '空行应提交恰好一个事件');
      expect(events.single.data, 'hello', reason: 'data 字段值应为 hello');
      expect(events.single.isDone, isFalse, reason: '普通文本不应被判为 [DONE]');
    });

    test('一个 chunk 内的两个事件会分别提交', () {
      final SseDecoder d = SseDecoder();
      final List<SseEvent> events = d.add('data: one\n\ndata: two\n\n');
      expect(events.map((SseEvent e) => e.data).toList(), <String>['one', 'two'],
          reason: '两个空行分隔的事件必须按顺序各自成帧');
    });

    test('CRLF 行尾按 LF 处理', () {
      final SseDecoder d = SseDecoder();
      final List<SseEvent> events = d.add('data: crlf\r\n\r\n');
      expect(events.length, 1, reason: 'CRLF 空行也应提交一个事件');
      expect(events.single.data, 'crlf', reason: '行尾的 \\r 必须被剥掉');
    });

    test('多行 data 用换行拼接', () {
      final SseDecoder d = SseDecoder();
      final List<SseEvent> events = d.add('data: line1\ndata: line2\n\n');
      expect(events.single.data, 'line1\nline2', reason: '多个 data 行必须用 \\n 连接成一个事件体');
    });

    test('注释与 keep-alive 行不产生事件', () {
      final SseDecoder d = SseDecoder();
      expect(d.add(': ping\n\n'), isEmpty, reason: '以冒号开头的注释行必须被忽略');
      expect(d.add('data: real\n\n').single.data, 'real', reason: '注释之后的数据仍应正常成帧');
    });

    test('[DONE] 被标记为完成且内容保持原样', () {
      final SseDecoder d = SseDecoder();
      final SseEvent e = d.add('data: [DONE]\n\n').single;
      expect(e.isDone, isTrue, reason: 'data 为 [DONE] 时 isDone 必须为 true');
      expect(e.data, '[DONE]', reason: 'isDone 不能改写 payload 本身');
    });

    test('一个 data 行被切成两个 chunk 仍是一个事件', () {
      final SseDecoder d = SseDecoder();
      expect(d.add('da'), isEmpty, reason: '不完整的一行必须先缓冲，不能提前成帧');
      expect(d.add('ta: hi\n\n').single.data, 'hi',
          reason: '拼回完整行后 data 应为 hi，说明切分点不影响语义');
    });

    test('空行本身被切分也不会丢事件', () {
      final SseDecoder d = SseDecoder();
      expect(d.add('data: hi\n'), isEmpty, reason: '只有一行 data 而没有空行时不应提交');
      expect(d.add('\n').single.data, 'hi', reason: '只有空行到达时才提交挂起的事件');
    });

    test('event 与 id 字段随事件提交并在下一个事件前重置', () {
      final SseDecoder d = SseDecoder();
      final List<SseEvent> events = d.add('event: chunk\nid: 7\ndata: x\n\ndata: y\n\n');
      expect(events.first.event, 'chunk', reason: 'event 字段应出现在第一个事件上');
      expect(events.first.id, '7', reason: 'id 字段应出现在第一个事件上');
      expect(events.last.event, isNull, reason: 'event 名不能被下一个事件继承');
      expect(events.last.id, isNull, reason: 'id 不能被下一个事件继承');
    });

    test('没有空行结尾的尾事件由 flush 提交', () {
      final SseDecoder d = SseDecoder();
      expect(d.add('data: tail\n'), isEmpty, reason: '缺少终止空行时 add 不应提交');
      final List<SseEvent> events = d.flush();
      expect(events.single.data, 'tail', reason: 'flush 必须提交缓冲区里残留的尾事件');
    });

    test('超过 maxLineLength 仍无换行时抛错，防止无界缓冲', () {
      final SseDecoder d = SseDecoder(maxLineLength: 8);
      expect(
        () => d.add('data: 0123456789'),
        throwsA(isA<StateError>()),
        reason: '服务端不换行时必须有界失败，而不是无限吃掉内存',
      );
    });
  });
}
