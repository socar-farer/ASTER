// 保护不变式：Claude/Gemini 的请求形状与 SSE 增量解析都必须可离线验证。
// 这里只测"构造"与"解析"两层，不联网、不 mock Dio：适配器把这两层做成纯函数，
// 网络层只是把它们串起来，所以协议回归不需要起服务。
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/text/sse.dart';
import 'package:aster_rp/data/adapters/anthropic.dart';
import 'package:aster_rp/data/adapters/gemini.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';

ProviderProfile _profile({
  ProviderKind kind = ProviderKind.anthropic,
  String baseUrl = 'https://api.anthropic.com/v1',
}) =>
    ProviderProfile(
      id: 'p1',
      name: 'test',
      kind: kind,
      baseUrl: baseUrl,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      defaultModel: 'test-model',
    );

AnthropicAdapter _anthropic({
  String baseUrl = 'https://api.anthropic.com/v1',
  String? apiKey = 'sk-ant-test',
}) =>
    AnthropicAdapter(
      profile: _profile(baseUrl: baseUrl),
      secret: (String ref) async => apiKey,
      apiKey: apiKey,
    );

GeminiAdapter _gemini({
  String baseUrl = 'https://generativelanguage.googleapis.com/v1beta',
  String? apiKey = 'gm-test',
}) =>
    GeminiAdapter(
      profile: _profile(kind: ProviderKind.gemini, baseUrl: baseUrl),
      secret: (String ref) async => apiKey,
      apiKey: apiKey,
    );

DioException _dioError({int? status, DioExceptionType type = DioExceptionType.badResponse}) {
  final RequestOptions ro = RequestOptions(path: '/v1/messages');
  return DioException(
    requestOptions: ro,
    type: type,
    response: status == null
        ? null
        : Response<Object?>(
            requestOptions: ro,
            statusCode: status,
            data: <String, Object?>{
              'error': <String, Object?>{'message': 'bad key'},
            },
          ),
  );
}

void main() {
  group('Anthropic 请求体', () {
    test('system 抽取为独立字段，末条消息与 system 都带 cache_control', () {
      final Map<String, Object?> body = _anthropic().buildBody(const GenerationRequest(
        model: 'claude-3-5-sonnet-latest',
        messages: <ChatMessage>[
          ChatMessage('system', '你是一位叙述者'),
          ChatMessage('user', '第一幕'),
          ChatMessage('assistant', '开场'),
          ChatMessage('user', '第二幕'),
        ],
        maxTokens: 512,
        temperature: 0.7,
      ));

      expect(body['model'], 'claude-3-5-sonnet-latest');
      expect(body['max_tokens'], 512);
      expect(body['stream'], isTrue);

      final List<Object?> system = body['system']! as List<Object?>;
      final Map<Object?, Object?> systemBlock = system.single as Map<Object?, Object?>;
      expect(systemBlock['text'], '你是一位叙述者');
      expect((systemBlock['cache_control']! as Map<Object?, Object?>)['type'], 'ephemeral');

      final List<Object?> messages = body['messages']! as List<Object?>;
      expect(messages.length, 3, reason: 'system 不应出现在 messages 里');
      expect((messages.first as Map<Object?, Object?>)['content'], '第一幕',
          reason: '非末条消息用紧凑的字符串 content');

      final List<Object?> lastBlocks = (messages.last as Map<Object?, Object?>)['content']! as List<Object?>;
      final Map<Object?, Object?> lastBlock = lastBlocks.single as Map<Object?, Object?>;
      expect(lastBlock['text'], '第二幕');
      expect((lastBlock['cache_control']! as Map<Object?, Object?>)['type'], 'ephemeral',
          reason: '前缀缓存断点必须落在最后一条内容块上');
    });

    test('连续同角色合并，assistant 打头时补一条 user', () {
      final Map<String, Object?> body = _anthropic().buildBody(const GenerationRequest(
        model: 'm',
        messages: <ChatMessage>[
          ChatMessage('user', 'a'),
          ChatMessage('user', 'b'),
          ChatMessage('assistant', 'c'),
        ],
      ));
      final List<Object?> messages = body['messages']! as List<Object?>;
      expect(messages.length, 2, reason: '两条连续 user 必须合并成一条');
      expect((messages.first as Map<Object?, Object?>)['content'], 'a\n\nb');
      expect((messages.first as Map<Object?, Object?>)['role'], 'user');

      final Map<String, Object?> onlyAssistant = _anthropic().buildBody(const GenerationRequest(
        model: 'm',
        messages: <ChatMessage>[ChatMessage('assistant', '续写')],
      ));
      final List<Object?> padded = onlyAssistant['messages']! as List<Object?>;
      expect(padded.length, 2);
      expect((padded.first as Map<Object?, Object?>)['role'], 'user');
      expect((padded.last as Map<Object?, Object?>)['role'], 'assistant');
    });

    test('prefill 追加为 assistant，stop 映射为 stop_sequences', () {
      final Map<String, Object?> body = _anthropic().buildBody(const GenerationRequest(
        model: 'm',
        messages: <ChatMessage>[ChatMessage('user', 'hi')],
        prefill: '{"ops":',
        stop: <String>['\n\nUser:'],
      ));
      final List<Object?> messages = body['messages']! as List<Object?>;
      expect(messages.length, 2);
      expect((messages.last as Map<Object?, Object?>)['role'], 'assistant');
      final List<Object?> blocks = (messages.last as Map<Object?, Object?>)['content']! as List<Object?>;
      expect((blocks.single as Map<Object?, Object?>)['text'], '{"ops":');
      expect(body['stop_sequences'], <String>['\n\nUser:']);
    });

    test('endpoint 对 /v1 与 /messages 只拼一次', () {
      expect(_anthropic(baseUrl: 'https://api.anthropic.com').endpoint,
          'https://api.anthropic.com/v1/messages');
      expect(_anthropic(baseUrl: 'https://api.anthropic.com/v1').endpoint,
          'https://api.anthropic.com/v1/messages');
      expect(_anthropic(baseUrl: 'https://api.anthropic.com/v1/').endpoint,
          'https://api.anthropic.com/v1/messages');
      expect(_anthropic(baseUrl: 'https://proxy.example/messages').endpoint,
          'https://proxy.example/messages');
      expect(_anthropic(baseUrl: 'https://api.anthropic.com/v1').modelsEndpoint,
          'https://api.anthropic.com/v1/models');
    });

    test('headers 带 x-api-key 与 anthropic-version，key 不进 URL', () async {
      final AnthropicAdapter a = _anthropic(apiKey: 'sk-ant-secret');
      final Map<String, String> h = await a.headers();
      expect(h['x-api-key'], 'sk-ant-secret');
      expect(h['anthropic-version'], AnthropicAdapter.apiVersion);
      expect(a.endpoint.contains('sk-ant-secret'), isFalse);
    });
  });

  group('Anthropic 流式解析', () {
    test('多行 data 帧与 event 行都能还原文本增量', () {
      final SseDecoder decoder = SseDecoder();
      final AnthropicStreamParser parser = AnthropicStreamParser();
      final List<GenerationChunk> chunks = <GenerationChunk>[];
      final List<SseEvent> events = decoder.add('event: content_block_delta\n'
          'data: {"type":"content_block_delta",\n'
          'data: "delta":{"type":"text_delta","text":"你"}}\n\n'
          'event: content_block_delta\n'
          'data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"好"}}\n\n');
      for (final SseEvent ev in events) {
        chunks.addAll(parser.add(ev));
      }
      expect(chunks.map((GenerationChunk c) => c.delta).join(), '你好');
    });

    test('thinking_delta 走 reasoningDelta，不混进正文', () {
      final AnthropicStreamParser parser = AnthropicStreamParser();
      final List<GenerationChunk> chunks = parser.add(const SseEvent(
        data: '{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"考虑"}}',
      ));
      expect(chunks.single.reasoningDelta, '考虑');
      expect(chunks.single.delta, isEmpty);
    });

    test('usage 汇总三路输入，cachedTokens 记录缓存读', () {
      final AnthropicStreamParser parser = AnthropicStreamParser();
      parser.add(const SseEvent(
        data: '{"type":"message_start","message":{"usage":'
            '{"input_tokens":10,"cache_read_input_tokens":100,'
            '"cache_creation_input_tokens":5,"output_tokens":0}}}',
      ));
      parser.add(const SseEvent(
        data: '{"type":"message_delta","delta":{"stop_reason":"end_turn"},'
            '"usage":{"output_tokens":42}}',
      ));
      parser.add(const SseEvent(data: '{"type":"message_stop"}'));

      expect(parser.completed, isTrue);
      final GenerationChunk done = parser.doneChunk();
      expect(done.done, isTrue);
      expect(done.usage!.promptTokens, 115, reason: '总输入 = input + cache_read + cache_creation');
      expect(done.usage!.completionTokens, 42);
      expect(done.usage!.cachedTokens, 100);
      expect(done.finishReason, 'end_turn');
    });

    test('error 事件映射为 ProviderException(server)', () {
      final AnthropicStreamParser parser = AnthropicStreamParser();
      expect(
        () => parser.add(const SseEvent(
          data: '{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}',
        )),
        throwsA(isA<ProviderException>()),
      );
    });

    test('DioException 映射：401/429/503/超时', () {
      final AnthropicAdapter a = _anthropic();
      expect(a.mapError(_dioError(status: 401)).kind, FailureKind.auth);
      expect(a.mapError(_dioError(status: 429)).kind, FailureKind.rateLimited);
      expect(a.mapError(_dioError(status: 503)).kind, FailureKind.server);
      expect(
        a.mapError(_dioError(type: DioExceptionType.receiveTimeout)).kind,
        FailureKind.timeout,
      );
      expect(a.mapError(_dioError(status: 401)).message, contains('bad key'));
    });
  });

  group('Gemini 请求体', () {
    test('systemInstruction、role 映射、合并与生成参数', () {
      final Map<String, Object?> body = _gemini().buildBody(const GenerationRequest(
        model: 'gemini-2.0-flash',
        messages: <ChatMessage>[
          ChatMessage('system', '旁白规则'),
          ChatMessage('user', '你好'),
          ChatMessage('user', '继续'),
          ChatMessage('assistant', '好'),
          ChatMessage('user', '然后'),
        ],
        temperature: 0.8,
        topP: 0.9,
        maxTokens: 300,
        stop: <String>['<END>'],
        presencePenalty: 0.1,
        frequencyPenalty: 0.2,
      ));

      final List<Object?> systemParts =
          (body['systemInstruction']! as Map<Object?, Object?>)['parts']! as List<Object?>;
      expect(systemParts.length, 1);
      expect((systemParts.single as Map<Object?, Object?>)['text'], '旁白规则');

      final List<Object?> contents = body['contents']! as List<Object?>;
      expect(contents.length, 3, reason: '连续 user 合并后只剩三条');
      expect((contents[0] as Map<Object?, Object?>)['role'], 'user');
      expect((contents[1] as Map<Object?, Object?>)['role'], 'model',
          reason: 'assistant 必须映射为 Gemini 的 model 角色');
      expect(contents[2] is Map<Object?, Object?>, isTrue);

      final Map<Object?, Object?> config = body['generationConfig']! as Map<Object?, Object?>;
      expect(config['maxOutputTokens'], 300);
      expect(config['temperature'], 0.8);
      expect(config['stopSequences'], <String>['<END>']);
      expect(config['presencePenalty'], 0.1);
      expect(config['frequencyPenalty'], 0.2);
    });

    test('endpoint 去重 models 前缀、stream 加 alt=sse、key 不进 URL', () {
      final GeminiAdapter g = _gemini();
      final String ep = g.endpoint(
        const GenerationRequest(model: 'models/gemini-2.0-flash', messages: <ChatMessage>[]),
      );
      expect(ep,
          'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.0-flash:streamGenerateContent?alt=sse');
      expect(ep.contains('key='), isFalse, reason: '默认走 x-goog-api-key，URL 不带 key');

      final String plain = g.endpoint(
        const GenerationRequest(model: 'gemini-2.0-flash', messages: <ChatMessage>[], stream: false),
      );
      expect(plain, endsWith(':generateContent'));
      expect(plain.contains('alt=sse'), isFalse);
      expect(g.modelsEndpoint, 'https://generativelanguage.googleapis.com/v1beta/models');
    });

    test('baseUrl 已带 ?key= 时原样保留查询，且不再加 header', () async {
      final GeminiAdapter g = _gemini(baseUrl: 'https://proxy.example/v1beta?key=pasted');
      final String ep = g.endpoint(
        const GenerationRequest(model: 'gemini-2.0-flash', messages: <ChatMessage>[]),
      );
      expect(ep,
          'https://proxy.example/v1beta/models/gemini-2.0-flash:streamGenerateContent?key=pasted&alt=sse');
      final Map<String, String> h = await g.headers();
      expect(h.containsKey('x-goog-api-key'), isFalse,
          reason: 'URL 自带 key 时尊重原样，不重复声明凭据');
    });

    test('headers 用 x-goog-api-key，且 key 不出现在 endpoint 里', () async {
      final GeminiAdapter g = _gemini(apiKey: 'gm-secret');
      final Map<String, String> h = await g.headers();
      expect(h['x-goog-api-key'], 'gm-secret');
      final String ep = g.endpoint(const GenerationRequest(model: 'm', messages: <ChatMessage>[]));
      expect(ep.contains('gm-secret'), isFalse);
    });
  });

  group('Gemini 流式解析', () {
    test('parts 正文与 thought 分离，usage 与 finishReason 归一', () {
      final GeminiStreamParser parser = GeminiStreamParser();
      final List<GenerationChunk> chunks = parser.add(const SseEvent(
        data: '{"candidates":[{"content":{"parts":['
            '{"text":"想"},{"text":"答","thought":true},{"text":"案"}]},'
            '"finishReason":"STOP"}],'
            '"usageMetadata":{"promptTokenCount":7,"candidatesTokenCount":3,'
            '"cachedContentTokenCount":2}}',
      ));
      expect(chunks.map((GenerationChunk c) => c.delta).join(), '想案');
      expect(
        chunks.where((GenerationChunk c) => c.reasoningDelta.isNotEmpty).single.reasoningDelta,
        '答',
      );
      expect(parser.finishReason, 'stop');
      expect(parser.usage.promptTokens, 7);
      expect(parser.usage.completionTokens, 3);
      expect(parser.usage.cachedTokens, 2);
    });

    test('error 事件按 code 分档；promptFeedback 映射为 contentFiltered', () {
      expect(
        () => GeminiStreamParser().add(const SseEvent(
          data: '{"error":{"code":429,"message":"quota exceeded"}}',
        )),
        throwsA(
          isA<ProviderException>().having(
            (ProviderException e) => e.kind,
            'kind',
            FailureKind.rateLimited,
          ),
        ),
      );
      expect(
        () => GeminiStreamParser().add(const SseEvent(
          data: '{"promptFeedback":{"blockReason":"SAFETY"}}',
        )),
        throwsA(
          isA<ProviderException>().having(
            (ProviderException e) => e.kind,
            'kind',
            FailureKind.contentFiltered,
          ),
        ),
      );
    });

    test('DioException 429 与超时的映射', () {
      final GeminiAdapter g = _gemini();
      expect(g.mapError(_dioError(status: 429)).kind, FailureKind.rateLimited);
      expect(
        g.mapError(_dioError(type: DioExceptionType.connectionTimeout)).kind,
        FailureKind.timeout,
      );
    });
  });

  group('向后兼容', () {
    test('新增采样字段为空时 OpenAI 请求体逐字节不变', () {
      final Map<String, Object?> plain =
          const GenerationRequest(model: 'm', messages: <ChatMessage>[ChatMessage('user', 'hi')])
              .toBody(const ProviderCapabilities());
      expect(plain.containsKey('frequency_penalty'), isFalse);
      expect(plain.containsKey('presence_penalty'), isFalse);
      expect(plain.containsKey('min_p'), isFalse);
      expect(plain.containsKey('reasoning_effort'), isFalse);

      final Map<String, Object?> tuned = const GenerationRequest(
        model: 'm',
        messages: <ChatMessage>[ChatMessage('user', 'hi')],
        frequencyPenalty: 0.3,
        presencePenalty: 0.4,
        minP: 0.05,
        reasoningEffort: 'high',
      ).toBody(const ProviderCapabilities(minP: true));
      expect(tuned['frequency_penalty'], 0.3);
      expect(tuned['presence_penalty'], 0.4);
      expect(tuned['min_p'], 0.05);
      expect(tuned['reasoning_effort'], 'high');
    });

    test('GenerationChunk/TokenUsage 的新字段有安全默认值', () {
      const GenerationChunk chunk = GenerationChunk();
      expect(chunk.reasoningDelta, isEmpty);
      expect(chunk.delta, isEmpty);
      const TokenUsage usage = TokenUsage();
      expect(usage.cachedTokens, 0);
      expect(usage.total, 0);
    });
  });
}
