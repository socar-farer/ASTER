import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../../core/domain/provider.dart';
import '../../core/failures.dart';
import '../../core/text/sse.dart';
import 'retry.dart';
import 'text_generation.dart';

/// Anthropic Messages API adapter (`POST /v1/messages`).
///
/// Three differences from the OpenAI chat-completions protocol drive this file:
///
///  * the system prompt is a top-level `system` field, not a message;
///  * messages must alternate `user`/`assistant` and start with `user`;
///  * prompt caching is opt-in per content block via `cache_control`.
///
/// Streaming events are parsed by [AnthropicStreamParser], which is public and
/// Dio-free so the wire shape is unit-testable without a network stack.
class AnthropicAdapter implements TextAdapter {
  AnthropicAdapter({
    required this.profile,
    required SecretResolver secret,
    String? apiKey,
    Dio? dio,
  })  : _secret = secret,
        _apiKey = apiKey,
        _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 20),
              receiveTimeout: Duration(milliseconds: profile.timeoutMs),
              sendTimeout: const Duration(seconds: 30),
              validateStatus: (int? code) => code != null && code < 500,
            ));

  /// The API version Anthropic pins clients to; unknown versions are rejected.
  static const String apiVersion = '2023-06-01';

  final ProviderProfile profile;
  final Dio _dio;
  final SecretResolver _secret;
  String? _apiKey;
  final Set<CancelToken> _inFlight = <CancelToken>{};

  @override
  void cancelCurrent() {
    for (final CancelToken token in _inFlight.toList(growable: false)) {
      if (!token.isCancelled) token.cancel('cancelled by user');
    }
    _inFlight.clear();
  }

  CancelToken _newToken() {
    final CancelToken token = CancelToken();
    _inFlight.add(token);
    return token;
  }

  Future<String?> _key() async {
    if (_apiKey != null) return _apiKey;
    final String? ref = profile.secretRef;
    if (ref == null || ref.isEmpty) return null;
    _apiKey = await _secret(ref);
    return _apiKey;
  }

  String get _base {
    String base = profile.baseUrl.trim();
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    return base;
  }

  /// `${baseUrl}/messages`, inserting or deduplicating `/v1` exactly once.
  String get endpoint {
    final String base = _base;
    if (base.endsWith('/messages')) return base;
    if (base.endsWith('/v1')) return '$base/messages';
    return '$base/v1/messages';
  }

  /// Models live one level above `messages` on the same `/v1` root.
  String get modelsEndpoint {
    final String base = _base;
    if (base.endsWith('/messages')) {
      return base.replaceFirst(RegExp(r'/messages$'), '/models');
    }
    if (base.endsWith('/v1')) return '$base/models';
    return '$base/v1/models';
  }

  /// Auth + protocol headers. `x-api-key` is the Messages API convention; the
  /// key never appears in the URL.
  Future<Map<String, String>> headers() async {
    final String? key = await _key();
    return <String, String>{
      'content-type': 'application/json',
      'accept': 'text/event-stream, application/json',
      'anthropic-version': apiVersion,
      if (key != null && key.isNotEmpty) 'x-api-key': key,
      ...profile.extraHeaders,
    };
  }

  /// Builds the Messages API body.
  ///
  /// Caching: two breakpoints, one on the last `system` block and one on the
  /// final message content block — together they mark the whole request prefix
  /// as cacheable, so the next turn can read it back instead of re-billing it.
  Map<String, Object?> buildBody(GenerationRequest request) {
    final List<String> systemLines = <String>[];
    final List<ChatMessage> dialogue = <ChatMessage>[];
    for (final ChatMessage m in request.messages) {
      if (m.role == 'system') {
        systemLines.add(m.content);
      } else {
        dialogue.add(m);
      }
    }

    // Anthropic rejects two turns with the same role, so fold them with a blank
    // line — the compiler sometimes emits consecutive system/character turns.
    final List<ChatMessage> merged = <ChatMessage>[];
    for (final ChatMessage m in dialogue) {
      final String role = m.role == 'assistant' ? 'assistant' : 'user';
      if (merged.isNotEmpty && merged.last.role == role) {
        merged[merged.length - 1] = ChatMessage(role, '${merged.last.content}\n\n${m.content}');
      } else {
        merged.add(ChatMessage(role, m.content));
      }
    }
    if (request.prefill != null && request.prefill!.isNotEmpty) {
      if (merged.isNotEmpty && merged.last.role == 'assistant') {
        merged[merged.length - 1] =
            ChatMessage('assistant', '${merged.last.content}\n\n${request.prefill!}');
      } else {
        merged.add(ChatMessage('assistant', request.prefill!));
      }
    }
    if (merged.isEmpty) {
      throw ProviderException(
        FailureKind.badRequest,
        'Anthropic 请求至少需要一条 user/assistant 消息',
        providerId: profile.id,
      );
    }
    // The API requires the first turn to be `user`; a lone prefill is padded.
    if (merged.first.role == 'assistant') {
      merged.insert(0, const ChatMessage('user', 'Continue.'));
    }

    final List<Object?> systemBlocks = <Object?>[
      for (int i = 0; i < systemLines.length; i += 1)
        <String, Object?>{
          'type': 'text',
          'text': systemLines[i],
          if (i == systemLines.length - 1)
            'cache_control': const <String, Object?>{'type': 'ephemeral'},
        },
    ];

    final List<Object?> messagesJson = <Object?>[
      for (int i = 0; i < merged.length; i += 1)
        if (i == merged.length - 1)
          <String, Object?>{
            'role': merged[i].role,
            'content': <Object?>[
              <String, Object?>{
                'type': 'text',
                'text': merged[i].content,
                'cache_control': const <String, Object?>{'type': 'ephemeral'},
              },
            ],
          }
        else
          <String, Object?>{'role': merged[i].role, 'content': merged[i].content},
    ];

    final ProviderCapabilities caps = profile.capabilities;
    final double maxTemperature = caps.maxTemperature > 0 && caps.maxTemperature < 1.0
        ? caps.maxTemperature.clamp(0.0, 1.0)
        : 1.0;
    return <String, Object?>{
      'model': request.model,
      'max_tokens': request.maxTokens > 0 ? request.maxTokens : 1,
      // The Messages API only accepts 0..1; OpenAI-style values are clamped
      // rather than rejected by a 400 the user cannot act on.
      if (caps.temperature)
        'temperature': request.temperature.clamp(0.0, maxTemperature).toDouble(),
      if (caps.topP) 'top_p': request.topP.clamp(0.0, 1.0).toDouble(),
      if (request.stop.isNotEmpty && caps.stopSequences) 'stop_sequences': request.stop,
      if (systemBlocks.isNotEmpty) 'system': systemBlocks,
      'messages': messagesJson,
      'stream': request.stream,
      ...request.extraBody,
    };
  }

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    if (!profile.capabilities.streaming) {
      final GenerationResult r = await complete(_nonStreaming(request));
      yield GenerationChunk(
        delta: r.text,
        usage: r.usage,
        done: true,
        finishReason: r.finishReason,
      );
      return;
    }

    final Map<String, String> headers = await this.headers();
    final Map<String, Object?> body = buildBody(request);

    final CancelToken token = _newToken();
    Response<ResponseBody> res;
    try {
      res = await _dio.post<ResponseBody>(
        endpoint,
        data: body,
        options: Options(
          responseType: ResponseType.stream,
          headers: headers,
          receiveTimeout: Duration(milliseconds: profile.timeoutMs),
        ),
        cancelToken: token,
      );
    } on DioException catch (e) {
      _inFlight.remove(token);
      throw mapError(e);
    }
    try {
      _checkStatus(res.statusCode);
    } on Object {
      _inFlight.remove(token);
      rethrow;
    }

    final ResponseBody? rb = res.data;
    if (rb == null) {
      _inFlight.remove(token);
      throw ProviderException(FailureKind.malformed, '空响应体', providerId: profile.id);
    }

    final SseDecoder decoder = SseDecoder();
    final AnthropicStreamParser parser = AnthropicStreamParser(providerId: profile.id);

    // `utf8.decoder` holds partial multi-byte sequences between chunks instead
    // of emitting replacement characters, so CJK prose survives any split.
    try {
      await for (final String text in utf8.decoder.bind(rb.stream)) {
        for (final SseEvent ev in decoder.add(text)) {
          for (final GenerationChunk chunk in parser.add(ev)) {
            yield chunk;
          }
          if (parser.completed) {
            yield parser.doneChunk();
            return;
          }
        }
      }
      for (final SseEvent ev in decoder.flush()) {
        for (final GenerationChunk chunk in parser.add(ev)) {
          yield chunk;
        }
        if (parser.completed) {
          yield parser.doneChunk();
          return;
        }
      }
    } on DioException catch (e) {
      throw mapError(e);
    } finally {
      _inFlight.remove(token);
    }
    yield parser.doneChunk();
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    final Map<String, String> headers = await this.headers();
    final Map<String, Object?> body = buildBody(_nonStreaming(request));
    final Stopwatch sw = Stopwatch()..start();

    int attempt = 0;
    while (true) {
      attempt += 1;
      final CancelToken token = _newToken();
      try {
        final Response<Object?> res = await _dio.post<Object?>(
          endpoint,
          data: body,
          options: Options(
            headers: headers,
            receiveTimeout: Duration(milliseconds: profile.timeoutMs),
          ),
          cancelToken: token,
        );
        _checkStatus(res.statusCode);
        final Object? data = res.data;
        if (data is! Map) {
          throw ProviderException(FailureKind.malformed, '响应不是 JSON 对象', providerId: profile.id);
        }
        final Map<String, Object?> map = (data as Map<Object?, Object?>).cast<String, Object?>();
        _throwIfError(map);
        sw.stop();
        return GenerationResult(
          text: _textFromContent(map['content']),
          usage: _usageFrom(map['usage']),
          finishReason: (map['stop_reason'] as String?) ?? '',
          model: (map['model'] as String?) ?? profile.defaultModel,
          latencyMs: sw.elapsedMilliseconds,
        );
      } on DioException catch (e) {
        final AppException mapped = mapError(e);
        if (attempt > profile.maxRetries || !mapped.isRetryable) throw mapped;
        await Future<void>.delayed(retryDelay(e, attempt));
      } finally {
        _inFlight.remove(token);
      }
    }
  }

  @override
  Future<bool> ping() async {
    try {
      final Map<String, String> headers = await this.headers();
      final Response<Object?> res = await _dio.get<Object?>(
        modelsEndpoint,
        options: Options(
          headers: headers,
          receiveTimeout: const Duration(seconds: 15),
          validateStatus: (int? c) => c != null && c < 500,
        ),
      );
      final int code = res.statusCode ?? 0;
      return code >= 200 && code < 300;
    } on DioException {
      return false;
    }
  }

  /// Maps transport failures onto the app taxonomy, identical in meaning to the
  /// OpenAI-compatible adapter so the UI never learns which protocol ran.
  AppException mapError(DioException e) {
    final int? code = e.response?.statusCode;
    String detail = '';
    final Object? d = e.response?.data;
    if (d is Map) {
      final Object? err = d['error'];
      detail = err is Map ? '${err['message']}' : '$d';
    } else if (d is String) {
      detail = d.length > 300 ? d.substring(0, 300) : d;
    }
    final FailureKind kind = switch (e.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout =>
        FailureKind.timeout,
      DioExceptionType.cancel => FailureKind.cancelled,
      DioExceptionType.connectionError => FailureKind.network,
      _ => code == null ? FailureKind.network : _kindForStatus(code),
    };
    return ProviderException(
      kind,
      detail.isEmpty ? '请求失败（${e.type.name}）' : detail,
      statusCode: code,
      providerId: profile.id,
    );
  }

  void _checkStatus(int? code) {
    if (code == null) return;
    if (code == 401 || code == 403) {
      throw ProviderException(
        FailureKind.auth,
        '认证失败（HTTP $code）：检查 API Key 是否有效',
        statusCode: code,
        providerId: profile.id,
      );
    }
    if (code >= 400) {
      throw ProviderException(
        _kindForStatus(code),
        '服务端返回 HTTP $code',
        statusCode: code,
        providerId: profile.id,
      );
    }
  }

  void _throwIfError(Map<String, Object?> map) {
    final Object? err = map['error'];
    if (err == null) return;
    throw ProviderException(
      FailureKind.server,
      '服务端错误：${err is Map ? err['message'] : err}',
      providerId: profile.id,
    );
  }

  TokenUsage _usageFrom(Object? raw) {
    if (raw is! Map) return const TokenUsage(estimated: true);
    final int input = (raw['input_tokens'] as num?)?.toInt() ?? 0;
    final int output = (raw['output_tokens'] as num?)?.toInt() ?? 0;
    final int cacheRead = (raw['cache_read_input_tokens'] as num?)?.toInt() ?? 0;
    final int cacheCreate = (raw['cache_creation_input_tokens'] as num?)?.toInt() ?? 0;
    // `input_tokens` excludes cache traffic, so total input is the sum of three.
    return TokenUsage(
      promptTokens: input + cacheRead + cacheCreate,
      completionTokens: output,
      cachedTokens: cacheRead,
    );
  }

  static String _textFromContent(Object? content) {
    if (content is! List) return '';
    final StringBuffer out = StringBuffer();
    for (final Object? block in content) {
      if (block is Map && block['type'] == 'text') {
        final Object? t = block['text'];
        if (t is String) out.write(t);
      }
    }
    return out.toString();
  }

  static FailureKind _kindForStatus(int code) {
    if (code == 401 || code == 403) return FailureKind.auth;
    if (code == 429) return FailureKind.rateLimited;
    if (code == 408 || code == 504) return FailureKind.timeout;
    if (code == 400 || code == 422) return FailureKind.badRequest;
    if (code == 402) return FailureKind.budgetExceeded;
    return FailureKind.server;
  }

  static GenerationRequest _nonStreaming(GenerationRequest request) => GenerationRequest(
        model: request.model,
        messages: request.messages,
        temperature: request.temperature,
        topP: request.topP,
        maxTokens: request.maxTokens,
        stream: false,
        stop: request.stop,
        prefill: request.prefill,
        extraBody: request.extraBody,
        frequencyPenalty: request.frequencyPenalty,
        presencePenalty: request.presencePenalty,
        minP: request.minP,
        reasoningEffort: request.reasoningEffort,
      );
}

/// Incremental parser for the Messages API SSE stream.
///
/// Public and Dio-free so a response trace can be replayed in unit tests.
class AnthropicStreamParser {
  AnthropicStreamParser({this.providerId});

  final String? providerId;

  int _input = 0;
  int _output = 0;
  int _cacheRead = 0;
  int _cacheCreate = 0;

  /// `stop_reason` from `message_delta`; null until the provider reports one.
  String? finishReason;

  /// Set by `message_stop` (or a `[DONE]` sentinel).
  bool completed = false;

  TokenUsage get usage => TokenUsage(
        promptTokens: _input + _cacheRead + _cacheCreate,
        completionTokens: _output,
        cachedTokens: _cacheRead,
      );

  GenerationChunk doneChunk() => GenerationChunk(
        done: true,
        usage: usage,
        finishReason: finishReason ?? 'stop',
      );

  /// Feeds one SSE event; returns the chunks it produced (possibly none).
  List<GenerationChunk> add(SseEvent event) {
    if (event.isDone) {
      completed = true;
      return const <GenerationChunk>[];
    }
    final Object? decoded = _tryJson(event.data);
    if (decoded is! Map<String, Object?>) {
      throw ProviderException(
        FailureKind.malformed,
        '无法解析流式事件：${event.data.length} 字符',
        providerId: providerId,
      );
    }
    final String type = (decoded['type'] as String?) ?? event.event ?? '';

    switch (type) {
      case 'message_start':
        final Object? message = decoded['message'];
        if (message is Map) _readUsage(message['usage']);
        return const <GenerationChunk>[];

      case 'content_block_delta':
        final Object? delta = decoded['delta'];
        if (delta is! Map) return const <GenerationChunk>[];
        if (delta['type'] == 'thinking_delta') {
          final Object? thinking = delta['thinking'];
          if (thinking is String && thinking.isNotEmpty) {
            return <GenerationChunk>[GenerationChunk(reasoningDelta: thinking)];
          }
          return const <GenerationChunk>[];
        }
        final Object? text = delta['text'];
        if (text is String && text.isNotEmpty) {
          return <GenerationChunk>[GenerationChunk(delta: text)];
        }
        return const <GenerationChunk>[];

      case 'message_delta':
        final Object? delta = decoded['delta'];
        if (delta is Map && delta['stop_reason'] is String) {
          finishReason = delta['stop_reason']! as String;
        }
        _readUsage(decoded['usage']);
        return const <GenerationChunk>[];

      case 'message_stop':
        completed = true;
        return const <GenerationChunk>[];

      case 'error':
        final Object? err = decoded['error'];
        throw ProviderException(
          FailureKind.server,
          '流式错误：${err is Map ? err['message'] : err}',
          providerId: providerId,
        );

      default:
        return const <GenerationChunk>[];
    }
  }

  void _readUsage(Object? raw) {
    if (raw is! Map) return;
    final int? input = (raw['input_tokens'] as num?)?.toInt();
    final int? output = (raw['output_tokens'] as num?)?.toInt();
    final int? cacheRead = (raw['cache_read_input_tokens'] as num?)?.toInt();
    final int? cacheCreate = (raw['cache_creation_input_tokens'] as num?)?.toInt();
    if (input != null) _input = input;
    if (output != null) _output = output;
    if (cacheRead != null) _cacheRead = cacheRead;
    if (cacheCreate != null) _cacheCreate = cacheCreate;
  }

  static Object? _tryJson(String data) {
    try {
      return jsonDecode(data);
    } on FormatException {
      return null;
    }
  }
}
