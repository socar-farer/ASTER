import '../../core/domain/asset.dart';
import '../../core/domain/provider.dart';
import '../../core/failures.dart';

/// Provider-neutral chat message.
class ChatMessage {
  const ChatMessage(this.role, this.content, {this.name});

  final String role;
  final String content;

  /// Optional speaker name forwarded by protocols that support it (OpenAI).
  final String? name;

  Map<String, Object?> toJson() => <String, Object?>{
        'role': role,
        'content': content,
        if (name != null && name!.isNotEmpty) 'name': name,
      };
}

class GenerationRequest {
  const GenerationRequest({
    required this.model,
    required this.messages,
    this.temperature = 0.9,
    this.topP = 0.95,
    this.maxTokens = 900,
    this.stream = true,
    this.stop = const <String>[],
    this.prefill,
    this.extraBody = const <String, Object?>{},
    this.frequencyPenalty,
    this.presencePenalty,
    this.minP,
    this.reasoningEffort,
  });

  final String model;
  final List<ChatMessage> messages;
  final double temperature;
  final double topP;
  final int maxTokens;
  final bool stream;
  final List<String> stop;

  /// Assistant prefill, for providers that support it (forces the state block).
  final String? prefill;

  final Map<String, Object?> extraBody;

  /// Sampler knobs beyond temperature/top_p. Null means "provider default", so
  /// the JSON body stays byte-identical for callers that do not set them.
  final double? frequencyPenalty;
  final double? presencePenalty;

  /// Min-p sampling, supported by local OpenAI-compatible servers only.
  final double? minP;

  /// OpenAI-style `reasoning_effort` (`low`/`medium`/`high`).
  final String? reasoningEffort;

  Map<String, Object?> toBody(ProviderCapabilities caps) {
    final double maxTemperature =
        caps.maxTemperature > 0 ? caps.maxTemperature.clamp(0.0, 2.0) : 2.0;
    final Map<String, Object?> body = <String, Object?>{
      'model': model,
      if (caps.temperature) 'temperature': temperature.clamp(0.0, maxTemperature).toDouble(),
      if (caps.topP) 'top_p': topP.clamp(0.0, 1.0).toDouble(),
      if (caps.maxCompletionTokens) 'max_completion_tokens': maxTokens else 'max_tokens': maxTokens,
      'stream': stream,
      if (stop.isNotEmpty && caps.stopSequences) 'stop': stop,
      if (frequencyPenalty != null && caps.frequencyPenalty)
        'frequency_penalty': frequencyPenalty!.clamp(-2.0, 2.0).toDouble(),
      if (presencePenalty != null && caps.presencePenalty)
        'presence_penalty': presencePenalty!.clamp(-2.0, 2.0).toDouble(),
      if (minP != null && caps.minP) 'min_p': minP!.clamp(0.0, 1.0).toDouble(),
      if (reasoningEffort != null) 'reasoning_effort': reasoningEffort,
      ...extraBody,
    };

    // Fold system messages into the first user message when the endpoint has no
    // system role — some local servers only accept user/assistant.
    final List<ChatMessage> msgs = <ChatMessage>[];
    if (!caps.systemRole) {
      final StringBuffer system = StringBuffer();
      for (final ChatMessage m in messages) {
        if (m.role == 'system') {
          system.writeln(m.content);
        } else {
          msgs.add(m);
        }
      }
      if (system.isNotEmpty) {
        if (msgs.isEmpty) {
          msgs.add(ChatMessage('user', system.toString().trim()));
        } else {
          msgs[0] = ChatMessage(
            msgs.first.role,
            '${system.toString().trim()}\n\n${msgs.first.content}',
            name: msgs.first.name,
          );
        }
      }
    } else {
      msgs.addAll(messages);
    }

    if (prefill != null && prefill!.isNotEmpty && caps.prefixCompletion) {
      msgs.add(ChatMessage('assistant', prefill!));
    }
    body['messages'] = msgs.map((ChatMessage m) => m.toJson()).toList();
    return body;
  }
}

/// One streamed piece.
class GenerationChunk {
  const GenerationChunk({
    this.delta = '',
    this.reasoningDelta = '',
    this.done = false,
    this.usage,
    this.finishReason,
  });

  final String delta;

  /// Thinking/reasoning text streamed separately from [delta], so the UI can
  /// show it in its own panel instead of mixing it into the prose.
  final String reasoningDelta;

  final bool done;
  final TokenUsage? usage;
  final String? finishReason;
}

class TokenUsage {
  const TokenUsage({
    this.promptTokens = 0,
    this.completionTokens = 0,
    this.cachedTokens = 0,
    this.estimated = false,
  });

  /// Total input tokens, including [cachedTokens] when the provider reports a
  /// breakdown (Anthropic's cache_read/cache_creation + input).
  final int promptTokens;

  final int completionTokens;

  /// Input tokens served from a provider-side prompt cache.
  final int cachedTokens;

  final bool estimated;

  int get total => promptTokens + completionTokens;
}

class GenerationResult {
  const GenerationResult({
    required this.text,
    required this.usage,
    this.finishReason = '',
    this.model = '',
    this.latencyMs = 0,
  });

  final String text;
  final TokenUsage usage;
  final String finishReason;
  final String model;
  final int latencyMs;
}

enum ImageJobState { unknown, queued, running, done, failed }

class ImageJobStatus {
  const ImageJobStatus(this.state, {this.bytes, this.error, this.progress = 0});

  final ImageJobState state;
  final List<int>? bytes;
  final String? error;
  final double progress;
}

/// One source image travelling with an image request.
class ImageReference {
  const ImageReference({
    required this.assetId,
    required this.path,
    required this.bytes,
    this.mime = 'image/png',
    this.width = 0,
    this.height = 0,
  });

  final String assetId;
  final String path;
  final List<int> bytes;
  final String mime;
  final int width;
  final int height;

  String get fileName => path.split(RegExp(r'[/\\]')).last;

  Map<String, Object?> toJson() => <String, Object?>{
        'assetId': assetId,
        'path': path,
        'mime': mime,
        'width': width,
        'height': height,
        'byteSize': bytes.length,
      };
}

/// The single request object every image adapter receives.
///
/// Replaces the growing positional argument list so a new mode (img2img,
/// character reference) can be added without breaking existing call sites.
class ImageRequest {
  const ImageRequest({
    required this.mode,
    required this.prompt,
    this.negativePrompt = '',
    this.width = 0,
    this.height = 0,
    this.seed,
    this.strength = 0.65,
    this.references = const <ImageReference>[],
    this.refAssetIds = const <String>[],
  });

  final ImageMode mode;
  final String prompt;
  final String negativePrompt;
  final int width;
  final int height;
  final int? seed;

  /// 0..1 denoise strength for img2img; lower keeps more of the source.
  final double strength;

  final List<ImageReference> references;
  final List<String> refAssetIds;

  bool get needsReferences => mode != ImageMode.text2img;

  ImageRequest copyWith({
    String? prompt,
    String? negativePrompt,
    double? strength,
    List<ImageReference>? references,
    List<String>? refAssetIds,
  }) =>
      ImageRequest(
        mode: mode,
        prompt: prompt ?? this.prompt,
        negativePrompt: negativePrompt ?? this.negativePrompt,
        width: width,
        height: height,
        seed: seed,
        strength: strength ?? this.strength,
        references: references ?? this.references,
        refAssetIds: refAssetIds ?? this.refAssetIds,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'mode': mode.name,
        'prompt': prompt,
        'negativePrompt': negativePrompt,
        'width': width,
        'height': height,
        'seed': seed,
        'strength': strength,
        'references': references.map((ImageReference r) => r.toJson()).toList(growable: false),
        'refAssetIds': refAssetIds,
      };
}

/// The two capabilities the app needs from a provider.
abstract class TextAdapter {
  /// Streams a completion. Must throw [AppException] subclasses, never
  /// provider-specific errors.
  Stream<GenerationChunk> stream(GenerationRequest request);

  /// Non-streaming completion, used by summarisation and suggestions where
  /// streaming would only complicate parsing.
  Future<GenerationResult> complete(GenerationRequest request);

  /// Cheap reachability + auth probe for the provider settings screen.
  Future<bool> ping();

  /// Aborts the in-flight HTTP call(s), when the adapter keeps one. Used by
  /// the play screen's stop button so a cancelled turn stops billing tokens
  /// instead of quietly streaming to a closed listener. Adapters without a
  /// cancellable transport keep the default no-op.
  void cancelCurrent() {}
}

abstract class ImageAdapter {
  /// Submits a prompt and streams progress until bytes are available.
  Stream<ImageJobStatus> generate({
    required String prompt,
    required String negativePrompt,
    String? seed,
  });

  /// Mode-aware entry point.
  ///
  /// The default deliberately rejects reference modes instead of falling back
  /// to text-to-image: a button labelled "img2img" must never quietly send a
  /// text-only request. Adapters that really support a mode override this.
  Stream<ImageJobStatus> generateRequest(ImageRequest request) {
    if (request.needsReferences) {
      return Stream<ImageJobStatus>.error(AppException(
        FailureKind.badRequest,
        '这个接口不支持${request.mode == ImageMode.characterRef ? '角色参考' : '图生图'}，'
        '请改用 ComfyUI 或选择文生图',
      ));
    }
    return generate(
      prompt: request.prompt,
      negativePrompt: request.negativePrompt,
      seed: request.seed?.toString(),
    );
  }

  Future<bool> ping();

  /// Aborts the in-flight HTTP call, when the adapter keeps one. Used by the
  /// task service's cancel action; adapters that cannot abort still stop
  /// locally because the service discards late bytes.
  void cancelCurrent() {}
}

/// Callback for adapters that need a secret resolved outside the DB.
typedef SecretResolver = Future<String?> Function(String secretRef);
