import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../../core/domain/provider.dart';
import '../../core/failures.dart';
import '../../core/text/sse.dart';
import 'retry.dart';
import 'text_generation.dart';

/// Google Gemini adapter (`models/{model}:streamGenerateContent`).
///
/// Wire differences from OpenAI: the system prompt is `systemInstruction`, the
/// assistant role is called `model`, sampler knobs live under `generationConfig`
/// and the key is normally sent as `x-goog-api-key` rather than in the URL.
///
/// Streaming events are parsed by [GeminiStreamParser], which is public and
/// Dio-free so the wire shape is unit-testable without a network stack.
class GeminiAdapter implements TextAdapter {
  GeminiAdapter({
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

  /// Used when the profile has no base URL yet.
  static const String defaultBaseUrl = 'https://generativelanguage.googleapis.com/v1beta';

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

  /// True when the user pasted a URL that already carries `?key=…`; in that case
  /// the query is preserved verbatim and no extra auth header is added.
  bool get _keyInUrl => profile.baseUrl.contains('key=');

  /// API root without query string and without a trailing `/models`.
  String get _root {
    String base = profile.baseUrl.trim();
    final int q = base.indexOf('?');
    if (q >= 0) base = base.substring(0, q);
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    if (base.endsWith('/models')) {
      base = base.substring(0, base.length - '/models'.length);
    }
    return base;
  }

  /// Query string already present on the user's base URL, if any.
  String get _existingQuery {
    final int q = profile.baseUrl.indexOf('?');
    return q < 0 ? '' : profile.baseUrl.substring(q + 1).trim();
  }

  String _modelName(String model) {
    String name = model.trim();
    if (name.startsWith('models/')) name = name.substring('models/'.length);
    return name;
  }

  /// `…/models/{model}:streamGenerateContent?alt=sse` (or `:generateContent`).
  ///
  /// Prefers the `x-goog-api-key` header, so the key is normally absent from the
  /// URL; a base URL that already carries `?key=…` is respected as-is.
  String endpoint(GenerationRequest request) {
    final String method = request.stream ? 'streamGenerateContent' : 'generateContent';
    final String path = '$_root/models/${_modelName(request.model)}:$method';
    final List<String> params = <String>[
      if (_existingQuery.isNotEmpty) _existingQuery,
      if (request.stream) 'alt=sse',
    ];
    return params.isEmpty ? path : '$path?${params.join('&')}';
  }

  String get modelsEndpoint => '$_root/models';

  Future<Map<String, String>> headers() async {
    final String? key = _keyInUrl ? null : await _key();
    return <String, String>{
      'content-type': 'application/json',
      'accept': 'text/event-stream, application/json',
      if (key != null && key.isNotEmpty) 'x-goog-api-key': key,
      ...profile.extraHeaders,
    };
  }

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

    // Gemini uses `model` where every other vendor says `assistant`; merge
    // consecutive same-role turns because the API expects an alternation.
    final List<ChatMessage> merged = <ChatMessage>[];
    for (final ChatMessage m in dialogue) {
      final String role = m.role == 'assistant' ? 'model' : 'user';
      if (merged.isNotEmpty && merged.last.role == role) {
        merged[merged.length - 1] = ChatMessage(role, '${merged.last.content}\n\n${m.content}');
      } else {
        merged.add(ChatMessage(role, m.content));
      }
    }
    if (request.prefill != null && request.prefill!.isNotEmpty) {
      if (merged.isNotEmpty && merged.last.role == 'model') {
        merged[merged.length - 1] =
            ChatMessage('model', '${merged.last.content}\n\n${request.prefill!}');
      } else {
        merged.add(ChatMessage('model', request.prefill!));
      }
    }
    if (merged.isEmpty) {
      throw ProviderException(
        FailureKind.badRequest,
        'Gemini 请求至少需要一条内容消息',
        providerId: profile.id,
      );
    }

    final ProviderCapabilities caps = profile.capabilities;
    final double maxTemperature =
        caps.maxTemperature > 0 ? caps.maxTemperature.clamp(0.0, 2.0) : 2.0;
    return <String, Object?>{
      if (systemLines.isNotEmpty)
        'systemInstruction': <String, Object?>{
          'parts': <Object?>[
            <String, Object?>{'text': systemLines.join('\n\n')},
          ],
        },
      'contents': <Object?>[
        for (final ChatMessage m in merged)
          <String, Object?>{
            'role': m.role,
            'parts': <Object?>[
              <String, Object?>{'text': m.content},
            ],
          },
      ],
      'generationConfig': <String, Object?>{
        if (caps.temperature)
          'temperature': request.temperature.clamp(0.0, maxTemperature).toDouble(),
        if (caps.topP) 'topP': request.topP.clamp(0.0, 1.0).toDouble(),
        'maxOutputTokens': request.maxTokens > 0 ? request.maxTokens : 1,
        if (request.stop.isNotEmpty && caps.stopSequences) 'stopSequences': request.stop,
        if (request.presencePenalty != null && caps.presencePenalty)
          'presencePenalty': request.presencePenalty!.clamp(-2.0, 2.0).toDouble(),
        if (request.frequencyPenalty != null && caps.frequencyPenalty)
          'frequencyPenalty': request.frequencyPenalty!.clamp(-2.0, 2.0).toDouble(),
      },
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
        endpoint(request),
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
    final GeminiStreamParser parser = GeminiStreamParser(providerId: profile.id);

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
          endpoint(_nonStreaming(request)),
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
          text: _textFromCandidates(map['candidates']),
          usage: _usageFrom(map['usageMetadata']),
          finishReason: _finishFromCandidates(map['candidates']) ?? '',
          model: (map['modelVersion'] as String?) ?? profile.defaultModel,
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

  /// Same taxonomy as the other text adapters, so the UI can stay protocol-blind.
  AppException mapError(DioException e) {
    final int? code = e.response?.statusCode;
    String detail = '';
    final Object? d = e.response?.data;
    if (d is Map) {
      final Object? err = d['error'];
      if (err is Map) {
        final Object? msg = err['message'];
        if (msg is String) detail = msg;
      } else {
        detail = '$d';
      }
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
    final Map<String, Object?> e = err is Map ? err.cast<String, Object?>() : <String, Object?>{};
    final int? code = (e['code'] as num?)?.toInt();
    throw ProviderException(
      code == null ? FailureKind.server : _kindForStatus(code),
      'Gemini 错误：${e['message'] ?? err}',
      statusCode: code,
      providerId: profile.id,
    );
  }

  TokenUsage _usageFrom(Object? raw) {
    if (raw is! Map) return const TokenUsage(estimated: true);
    return TokenUsage(
      promptTokens: (raw['promptTokenCount'] as num?)?.toInt() ?? 0,
      completionTokens: (raw['candidatesTokenCount'] as num?)?.toInt() ?? 0,
      cachedTokens: (raw['cachedContentTokenCount'] as num?)?.toInt() ?? 0,
    );
  }

  static String _textFromCandidates(Object? candidates) {
    if (candidates is! List || candidates.isEmpty) return '';
    final Object? first = candidates.first;
    if (first is! Map) return '';
    final Object? content = first['content'];
    if (content is! Map) return '';
    final Object? parts = content['parts'];
    if (parts is! List) return '';
    final StringBuffer out = StringBuffer();
    for (final Object? part in parts) {
      if (part is! Map || part['thought'] == true) continue;
      final Object? text = part['text'];
      if (text is String) out.write(text);
    }
    return out.toString();
  }

  static String? _finishFromCandidates(Object? candidates) {
    if (candidates is! List || candidates.isEmpty) return null;
    final Object? first = candidates.first;
    if (first is! Map) return null;
    final Object? reason = first['finishReason'];
    return reason is String && reason.isNotEmpty ? normalizeFinishReason(reason) : null;
  }

  /// Gemini's SCREAMING_CASE reasons mapped onto the OpenAI vocabulary the rest
  /// of the app already compares against.
  static String normalizeFinishReason(String reason) => switch (reason) {
        'STOP' => 'stop',
        'MAX_TOKENS' => 'length',
        'SAFETY' || 'RECITATION' || 'BLOCKLIST' => 'content_filter',
        _ => reason.toLowerCase(),
      };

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

/// Incremental parser for `streamGenerateContent?alt=sse`.
///
/// Public and Dio-free so a response trace can be replayed in unit tests.
class GeminiStreamParser {
  GeminiStreamParser({this.providerId});

  final String? providerId;

  int _prompt = 0;
  int _candidate = 0;
  int _cached = 0;

  String? finishReason;
  bool completed = false;

  TokenUsage get usage => TokenUsage(
        promptTokens: _prompt,
        completionTokens: _candidate,
        cachedTokens: _cached,
      );

  GenerationChunk doneChunk() => GenerationChunk(
        done: true,
        usage: usage,
        finishReason: finishReason ?? 'stop',
      );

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

    final Object? err = decoded['error'];
    if (err != null) {
      final Map<String, Object?> e =
          err is Map ? err.cast<String, Object?>() : <String, Object?>{};
      final int? code = (e['code'] as num?)?.toInt();
      throw ProviderException(
        code == null ? FailureKind.server : GeminiAdapter._kindForStatus(code),
        'Gemini 错误：${e['message'] ?? err}',
        statusCode: code,
        providerId: providerId,
      );
    }

    // A blocked prompt arrives as a normal-looking chunk with no candidates.
    final Object? feedback = decoded['promptFeedback'];
    if (feedback is Map && feedback['blockReason'] is String) {
      throw ProviderException(
        FailureKind.contentFiltered,
        '内容被安全策略拦截（${feedback['blockReason']}）',
        providerId: providerId,
      );
    }

    final List<GenerationChunk> chunks = <GenerationChunk>[];
    final Object? candidates = decoded['candidates'];
    if (candidates is List && candidates.isNotEmpty) {
      final Object? first = candidates.first;
      if (first is Map<String, Object?>) {
        final Object? reason = first['finishReason'];
        if (reason is String && reason.isNotEmpty) {
          finishReason = GeminiAdapter.normalizeFinishReason(reason);
        }
        final Object? content = first['content'];
        if (content is Map<String, Object?>) {
          final Object? parts = content['parts'];
          if (parts is List) {
            for (final Object? part in parts) {
              if (part is! Map<String, Object?>) continue;
              final Object? text = part['text'];
              if (text is! String || text.isEmpty) continue;
              if (part['thought'] == true) {
                chunks.add(GenerationChunk(reasoningDelta: text));
              } else {
                chunks.add(GenerationChunk(delta: text));
              }
            }
          }
        }
      }
    }

    final Object? meta = decoded['usageMetadata'];
    if (meta is Map) {
      final int? prompt = (meta['promptTokenCount'] as num?)?.toInt();
      final int? candidate = (meta['candidatesTokenCount'] as num?)?.toInt();
      final int? cached = (meta['cachedContentTokenCount'] as num?)?.toInt();
      if (prompt != null) _prompt = prompt;
      if (candidate != null) _candidate = candidate;
      if (cached != null) _cached = cached;
    }

    return chunks;
  }

  static Object? _tryJson(String data) {
    try {
      return jsonDecode(data);
    } on FormatException {
      return null;
    }
  }
}
