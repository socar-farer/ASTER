import 'dart:convert';

import 'common.dart';

enum ProviderKind {
  /// Any endpoint speaking the OpenAI chat-completions protocol.
  openAiCompatible,

  /// ComfyUI for image generation.
  comfyUi,

  /// Anthropic Messages API (`/v1/messages`).
  anthropic,

  /// Google Gemini API (`models/{model}:streamGenerateContent`).
  gemini,

  /// OpenAI Images API (`/images/generations`): gpt-image-1, dall-e-3.
  openAiImage,

  /// Stability AI image API (`/stable-image/generate/{model}`).
  stability,

  /// Volcano Engine Ark image API (Doubao Seedream / Jimeng),
  /// OpenAI-style `POST /images/generations`.
  volcanoArk,
}

extension ProviderKindDefaults on ProviderKind {
  /// Default API root for the native protocols.
  ///
  /// Null for the kinds whose base URL is inherently user supplied: an
  /// OpenAI-compatible gateway and a local ComfyUI server.
  String? get defaultBaseUrl => switch (this) {
        ProviderKind.anthropic => 'https://api.anthropic.com/v1',
        ProviderKind.gemini => 'https://generativelanguage.googleapis.com/v1beta',
        ProviderKind.openAiImage => 'https://api.openai.com/v1',
        ProviderKind.stability => 'https://api.stability.ai/v2beta',
        ProviderKind.volcanoArk => 'https://ark.cn-beijing.volces.com/api/v3',
        ProviderKind.openAiCompatible || ProviderKind.comfyUi => null,
      };

  /// Model name prefilled when this kind is picked in the settings sheet.
  String get suggestedModel => switch (this) {
        ProviderKind.openAiImage => 'gpt-image-1',
        ProviderKind.stability => 'core',
        ProviderKind.volcanoArk => 'doubao-seedream-3-0-t2i-250415',
        ProviderKind.openAiCompatible => 'gpt-4o-mini',
        ProviderKind.anthropic => 'claude-sonnet-4-20250514',
        ProviderKind.gemini => 'gemini-2.5-flash',
        ProviderKind.comfyUi => '',
      };

  /// Whether this kind produces pictures rather than text.
  bool get isImageKind =>
      this == ProviderKind.comfyUi ||
      this == ProviderKind.openAiImage ||
      this == ProviderKind.stability ||
      this == ProviderKind.volcanoArk;

  /// Whether this kind can drive conversation, summaries and suggestions.
  bool get isTextKind => !isImageKind;
}

/// What an endpoint can actually do. The UI hides features instead of offering
/// buttons that can only fail.
class ProviderCapabilities {
  const ProviderCapabilities({
    this.text = true,
    this.streaming = true,
    this.vision = false,
    this.imageGeneration = false,
    this.jsonMode = false,
    this.systemRole = true,
    this.prefixCompletion = false,
    this.imageToImage = false,
    this.characterReference = false,
    this.negativePrompt = true,
    this.seedControl = true,
    this.sizeControl = true,
    this.maxReferenceImages = 0,
    this.temperature = true,
    this.topP = true,
    this.frequencyPenalty = true,
    this.presencePenalty = true,
    // Safe default: official OpenAI rejects `min_p`; local servers opt in.
    this.minP = false,
    this.stopSequences = true,
    this.maxTemperature = 2.0,
    this.maxCompletionTokens = false,
  });

  final bool text;
  final bool streaming;
  final bool vision;
  final bool imageGeneration;
  final bool jsonMode;

  /// Some providers only accept `user`/`assistant`; the adapter folds the
  /// system prompt into the first user message when this is false.
  final bool systemRole;

  /// Supports an assistant prefill (used to force the state block).
  final bool prefixCompletion;

  /// Accepts a source image plus a strength/denoise value.
  final bool imageToImage;

  /// Accepts one or more character reference images.
  final bool characterReference;

  /// Whether the real request carries a negative prompt. When false the preview
  /// says "not sent" instead of letting the user believe it took effect.
  final bool negativePrompt;

  /// Whether [ImageRequest.seed] is actually transmitted.
  final bool seedControl;

  /// Whether width/height (or aspect ratio) is actually transmitted.
  final bool sizeControl;

  /// Upper bound on reference images; 0 disables reference modes entirely.
  final int maxReferenceImages;

  /// Sampling knobs the wire protocol really accepts. The resolver drops any
  /// value the endpoint would reject instead of letting a valid setting turn
  /// into a 400 the player cannot act on. Users can correct these per provider
  /// for non-standard OpenAI-compatible servers.
  final bool temperature;
  final bool topP;
  final bool frequencyPenalty;
  final bool presencePenalty;
  final bool minP;
  final bool stopSequences;

  /// Upper bound accepted for `temperature` (Claude is 0..1, the others 0..2).
  final double maxTemperature;

  /// Send `max_completion_tokens` instead of `max_tokens` (OpenAI reasoning
  /// models). Only meaningful for the OpenAI-compatible protocol.
  final bool maxCompletionTokens;

  /// Safe defaults per wire protocol. Users can still correct these in the
  /// provider editor, but a fresh ComfyUI endpoint is immediately usable for
  /// img2img while a text-only gateway can never show a fake reference button.
  static ProviderCapabilities forKind(ProviderKind kind) => switch (kind) {
        ProviderKind.comfyUi => const ProviderCapabilities(
            text: false,
            streaming: false,
            imageGeneration: true,
            imageToImage: true,
            characterReference: true,
            negativePrompt: true,
            seedControl: true,
            sizeControl: true,
            maxReferenceImages: 4,
          ),
        ProviderKind.openAiImage => const ProviderCapabilities(
            text: false,
            streaming: false,
            imageGeneration: true,
            // `/images/edits` takes reference images. gpt-image-1 accepts several
            // under `image[]`; dall-e-2 accepts one, and the adapter rejects a
            // multi-reference request rather than dropping the extras.
            imageToImage: true,
            characterReference: true,
            negativePrompt: false,
            seedControl: false,
            sizeControl: true,
            maxReferenceImages: 4,
          ),
        ProviderKind.stability => const ProviderCapabilities(
            text: false,
            streaming: false,
            imageGeneration: true,
            // One source image plus `strength` on the same generate route.
            imageToImage: true,
            characterReference: true,
            negativePrompt: true,
            seedControl: true,
            sizeControl: true,
            maxReferenceImages: 1,
          ),
        ProviderKind.volcanoArk => const ProviderCapabilities(
            text: false,
            streaming: false,
            imageGeneration: true,
            // Seedream takes a single source image as a data URL.
            imageToImage: true,
            characterReference: true,
            negativePrompt: false,
            seedControl: true,
            sizeControl: true,
            maxReferenceImages: 1,
          ),
        ProviderKind.anthropic => const ProviderCapabilities(
            frequencyPenalty: false,
            presencePenalty: false,
            minP: false,
            maxTemperature: 1.0,
            // Anthropic Messages natively continues a trailing assistant turn.
            prefixCompletion: true,
          ),
        ProviderKind.gemini => const ProviderCapabilities(minP: false),
        ProviderKind.openAiCompatible => const ProviderCapabilities(minP: false),
      };

  ProviderCapabilities copyWith({
    bool? text,
    bool? streaming,
    bool? vision,
    bool? imageGeneration,
    bool? jsonMode,
    bool? systemRole,
    bool? prefixCompletion,
    bool? imageToImage,
    bool? characterReference,
    bool? negativePrompt,
    bool? seedControl,
    bool? sizeControl,
    int? maxReferenceImages,
    bool? temperature,
    bool? topP,
    bool? frequencyPenalty,
    bool? presencePenalty,
    bool? minP,
    bool? stopSequences,
    double? maxTemperature,
    bool? maxCompletionTokens,
  }) =>
      ProviderCapabilities(
        text: text ?? this.text,
        streaming: streaming ?? this.streaming,
        vision: vision ?? this.vision,
        imageGeneration: imageGeneration ?? this.imageGeneration,
        jsonMode: jsonMode ?? this.jsonMode,
        systemRole: systemRole ?? this.systemRole,
        prefixCompletion: prefixCompletion ?? this.prefixCompletion,
        imageToImage: imageToImage ?? this.imageToImage,
        characterReference: characterReference ?? this.characterReference,
        negativePrompt: negativePrompt ?? this.negativePrompt,
        seedControl: seedControl ?? this.seedControl,
        sizeControl: sizeControl ?? this.sizeControl,
        maxReferenceImages: maxReferenceImages ?? this.maxReferenceImages,
        temperature: temperature ?? this.temperature,
        topP: topP ?? this.topP,
        frequencyPenalty: frequencyPenalty ?? this.frequencyPenalty,
        presencePenalty: presencePenalty ?? this.presencePenalty,
        minP: minP ?? this.minP,
        stopSequences: stopSequences ?? this.stopSequences,
        maxTemperature: maxTemperature ?? this.maxTemperature,
        maxCompletionTokens: maxCompletionTokens ?? this.maxCompletionTokens,
      );

  Json toJson() => <String, Object?>{
        'text': text,
        'streaming': streaming,
        'vision': vision,
        'imageGeneration': imageGeneration,
        'jsonMode': jsonMode,
        'systemRole': systemRole,
        'prefixCompletion': prefixCompletion,
        'imageToImage': imageToImage,
        'characterReference': characterReference,
        'negativePrompt': negativePrompt,
        'seedControl': seedControl,
        'sizeControl': sizeControl,
        'maxReferenceImages': maxReferenceImages,
        'temperature': temperature,
        'topP': topP,
        'frequencyPenalty': frequencyPenalty,
        'presencePenalty': presencePenalty,
        'minP': minP,
        'stopSequences': stopSequences,
        'maxTemperature': maxTemperature,
        'maxCompletionTokens': maxCompletionTokens,
      };

  static ProviderCapabilities fromJson(Json? j, {ProviderKind? kind}) {
    final ProviderCapabilities d =
        kind == null ? const ProviderCapabilities() : ProviderCapabilities.forKind(kind);
    if (j == null || j.isEmpty) return d;
    return ProviderCapabilities(
      text: j['text'] is bool ? j['text']! as bool : d.text,
      streaming: j['streaming'] is bool ? j['streaming']! as bool : d.streaming,
      vision: j['vision'] is bool ? j['vision']! as bool : d.vision,
      imageGeneration:
          j['imageGeneration'] is bool ? j['imageGeneration']! as bool : d.imageGeneration,
      jsonMode: j['jsonMode'] is bool ? j['jsonMode']! as bool : d.jsonMode,
      systemRole: j['systemRole'] is bool ? j['systemRole']! as bool : d.systemRole,
      prefixCompletion:
          j['prefixCompletion'] is bool ? j['prefixCompletion']! as bool : d.prefixCompletion,
      imageToImage: j['imageToImage'] is bool ? j['imageToImage']! as bool : d.imageToImage,
      characterReference:
          j['characterReference'] is bool ? j['characterReference']! as bool : d.characterReference,
      negativePrompt: j['negativePrompt'] is bool ? j['negativePrompt']! as bool : d.negativePrompt,
      seedControl: j['seedControl'] is bool ? j['seedControl']! as bool : d.seedControl,
      sizeControl: j['sizeControl'] is bool ? j['sizeControl']! as bool : d.sizeControl,
      maxReferenceImages: intOr(j['maxReferenceImages'], d.maxReferenceImages),
      temperature: j['temperature'] is bool ? j['temperature']! as bool : d.temperature,
      topP: j['topP'] is bool ? j['topP']! as bool : d.topP,
      frequencyPenalty:
          j['frequencyPenalty'] is bool ? j['frequencyPenalty']! as bool : d.frequencyPenalty,
      presencePenalty:
          j['presencePenalty'] is bool ? j['presencePenalty']! as bool : d.presencePenalty,
      minP: j['minP'] is bool ? j['minP']! as bool : d.minP,
      stopSequences: j['stopSequences'] is bool ? j['stopSequences']! as bool : d.stopSequences,
      maxTemperature: ((j['maxTemperature'] as num?)?.toDouble() ?? d.maxTemperature)
          .clamp(0.1, 2.0)
          .toDouble(),
      maxCompletionTokens: j['maxCompletionTokens'] is bool
          ? j['maxCompletionTokens']! as bool
          : d.maxCompletionTokens,
    );
  }
}

class ComfyConfig {
  const ComfyConfig({
    this.serverUrl = 'http://127.0.0.1:8188',
    this.workflowJson = '',
    this.positiveNode = 'prompt',
    this.negativeNode = 'negative',
    this.steps = 28,
    this.cfg = 7,
    this.width = 832,
    this.height = 1216,
    this.samplerName = 'euler',
  });

  final String serverUrl;

  /// Raw ComfyUI API workflow (the "Save (API format)" JSON), with prompt nodes
  /// addressed by [positiveNode]/[negativeNode] titles.
  final String workflowJson;

  final String positiveNode;
  final String negativeNode;
  final int steps;
  final double cfg;
  final int width;
  final int height;
  final String samplerName;

  Json toJson() => <String, Object?>{
        'serverUrl': serverUrl,
        'workflowJson': workflowJson,
        'positiveNode': positiveNode,
        'negativeNode': negativeNode,
        'steps': steps,
        'cfg': cfg,
        'width': width,
        'height': height,
        'samplerName': samplerName,
      };

  static ComfyConfig fromJson(Json? j) {
    if (j == null || j.isEmpty) return const ComfyConfig();
    const ComfyConfig d = ComfyConfig();
    return ComfyConfig(
      serverUrl: strOrNull(j['serverUrl']) ?? d.serverUrl,
      workflowJson: (j['workflowJson'] as String?) ?? d.workflowJson,
      positiveNode: strOrNull(j['positiveNode']) ?? d.positiveNode,
      negativeNode: strOrNull(j['negativeNode']) ?? d.negativeNode,
      steps: intOr(j['steps'], d.steps),
      cfg: (j['cfg'] as num?)?.toDouble() ?? d.cfg,
      width: intOr(j['width'], d.width),
      height: intOr(j['height'], d.height),
      samplerName: strOrNull(j['samplerName']) ?? d.samplerName,
    );
  }
}

/// An endpoint the user configured. API keys are *never* stored here: [secretRef]
/// names an entry in the platform keychain, so a database export cannot leak it.
class ProviderProfile {
  const ProviderProfile({
    required this.id,
    required this.name,
    required this.kind,
    required this.baseUrl,
    required this.createdAt,
    required this.updatedAt,
    this.secretRef,
    this.defaultModel = '',
    this.models = const <String>[],
    this.capabilities = const ProviderCapabilities(),
    this.timeoutMs = 120000,
    this.maxRetries = 2,
    this.contextWindow = 8000,
    this.enabled = true,
    this.extraHeaders = const <String, String>{},
    this.comfy = const ComfyConfig(),
    this.lastCheckedAt,
    this.lastCheckOk,
  });

  final String id;
  final String name;
  final ProviderKind kind;
  final String baseUrl;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// Keychain entry name, e.g. `provider/<id>/apiKey`.
  final String? secretRef;

  final String defaultModel;
  final List<String> models;
  final ProviderCapabilities capabilities;
  final int timeoutMs;
  final int maxRetries;

  /// Tokens accepted by the model; used to cap compiled context.
  final int contextWindow;

  final bool enabled;

  /// Extra HTTP headers (e.g. `HTTP-Referer` for OpenRouter).
  final Map<String, String> extraHeaders;

  final ComfyConfig comfy;
  final DateTime? lastCheckedAt;
  final bool? lastCheckOk;

  bool get needsKey => secretRef != null && secretRef!.isNotEmpty;

  ProviderProfile copyWith({
    String? name,
    String? baseUrl,
    String? secretRef,
    String? defaultModel,
    List<String>? models,
    ProviderCapabilities? capabilities,
    int? timeoutMs,
    int? maxRetries,
    int? contextWindow,
    bool? enabled,
    Map<String, String>? extraHeaders,
    ComfyConfig? comfy,
    DateTime? updatedAt,
    DateTime? lastCheckedAt,
    bool? lastCheckOk,
  }) {
    return ProviderProfile(
      id: id,
      name: name ?? this.name,
      kind: kind,
      baseUrl: baseUrl ?? this.baseUrl,
      secretRef: secretRef ?? this.secretRef,
      defaultModel: defaultModel ?? this.defaultModel,
      models: models ?? this.models,
      capabilities: capabilities ?? this.capabilities,
      timeoutMs: timeoutMs ?? this.timeoutMs,
      maxRetries: maxRetries ?? this.maxRetries,
      contextWindow: contextWindow ?? this.contextWindow,
      enabled: enabled ?? this.enabled,
      extraHeaders: extraHeaders ?? this.extraHeaders,
      comfy: comfy ?? this.comfy,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      lastCheckedAt: lastCheckedAt ?? this.lastCheckedAt,
      lastCheckOk: lastCheckOk ?? this.lastCheckOk,
    );
  }

  static ProviderProfile fromRow(Row r) {
    final ProviderKind kind = ProviderKind.values.firstWhere(
      (ProviderKind k) => k.name == r['kind'],
      orElse: () => ProviderKind.openAiCompatible,
    );
    return ProviderProfile(
      id: r['id']! as String,
      name: (r['name'] as String?) ?? '',
      kind: kind,
      baseUrl: (r['base_url'] as String?) ?? '',
      secretRef: strOrNull(r['secret_ref']),
      defaultModel: (r['default_model'] as String?) ?? '',
      models: r['models'] is String ? _strings(r['models']! as String) : const <String>[],
      capabilities: ProviderCapabilities.fromJson(_json(r['capabilities']), kind: kind),
      timeoutMs: intOr(r['timeout_ms'], 120000),
      maxRetries: intOr(r['max_retries'], 2),
      contextWindow: intOr(r['context_window'], 8000),
      enabled: intOr(r['enabled'], 1) != 0,
      extraHeaders: _stringMap(r['extra_headers']),
      comfy: ComfyConfig.fromJson(_json(r['comfy'])),
      createdAt: dtOf(r['created_at'] as int?),
      updatedAt: dtOf(r['updated_at'] as int?),
      lastCheckedAt: r['last_checked_at'] == null ? null : dtOf(r['last_checked_at'] as int?),
      lastCheckOk: r['last_check_ok'] == null ? null : intOr(r['last_check_ok'], 0) != 0,
    );
  }

  Row toRow() => <String, Object?>{
        'id': id,
        'name': name,
        'kind': kind.name,
        'base_url': baseUrl,
        'secret_ref': secretRef,
        'default_model': defaultModel,
        'models': jsonEncode(models),
        'capabilities': jsonEncode(capabilities.toJson()),
        'timeout_ms': timeoutMs,
        'max_retries': maxRetries,
        'context_window': contextWindow,
        'enabled': enabled ? 1 : 0,
        'extra_headers': jsonEncode(extraHeaders),
        'comfy': jsonEncode(comfy.toJson()),
        'created_at': msOf(createdAt),
        'updated_at': msOf(updatedAt),
        'last_checked_at': lastCheckedAt == null ? null : msOf(lastCheckedAt!),
        'last_check_ok': lastCheckOk == null ? null : (lastCheckOk! ? 1 : 0),
      };
}

/// The kinds of payload that can leave the device. Each is authorized separately.
enum DataCategory {
  /// Conversation text (chat completions).
  chat,

  /// Memory/summary/lore text embedded in a prompt. Separate from [chat] because
  /// users often accept sending the current scene but not their private notes.
  memory,

  /// Images sent to a vision model.
  vision,

  /// Prompts sent to an image generator.
  imagePrompt,

  /// Reference image bytes sent to an image generator (img2img / character
  /// reference). Deliberately separate from [vision]: allowing a picture to be
  /// described by a text model is not consent to upload it to a drawing model.
  imageInput,
}

/// One grant: story x provider x category. Absence of a grant means denied.
class ProviderGrant {
  const ProviderGrant({
    required this.storyId,
    required this.providerId,
    required this.category,
    required this.allowed,
    required this.updatedAt,
  });

  final String storyId;
  final String providerId;
  final DataCategory category;
  final bool allowed;
  final DateTime updatedAt;

  static ProviderGrant fromRow(Row r) => ProviderGrant(
        storyId: r['story_id']! as String,
        providerId: r['provider_id']! as String,
        category: DataCategory.values.firstWhere(
          (DataCategory c) => c.name == r['category'],
          orElse: () => DataCategory.chat,
        ),
        allowed: intOr(r['allowed'], 0) != 0,
        updatedAt: dtOf(r['updated_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'story_id': storyId,
        'provider_id': providerId,
        'category': category.name,
        'allowed': allowed ? 1 : 0,
        'updated_at': msOf(updatedAt),
      };
}

/// Deny-by-default authorization lookups.
class AuthorizationMatrix {
  const AuthorizationMatrix(this.grants);

  final List<ProviderGrant> grants;

  bool allows({
    required String storyId,
    required String providerId,
    required DataCategory category,
  }) {
    for (final ProviderGrant g in grants) {
      if (g.storyId == storyId && g.providerId == providerId && g.category == category) {
        return g.allowed;
      }
    }
    return false;
  }

  /// Categories a provider may receive for a story, for the UI checklist.
  Map<DataCategory, bool> snapshot({required String storyId, required String providerId}) =>
      <DataCategory, bool>{
        for (final DataCategory c in DataCategory.values)
          c: allows(storyId: storyId, providerId: providerId, category: c),
      };
}

/// An audit row for every outbound payload, so the privacy screen can show a
/// truthful history of what left the device.
class OutboundAudit {
  const OutboundAudit({
    required this.id,
    required this.storyId,
    required this.providerId,
    required this.category,
    required this.createdAt,
    this.turnId,
    this.estimatedTokens = 0,
    this.model = '',
    this.destination = '',
  });

  final String id;
  final String storyId;
  final String providerId;
  final DataCategory category;
  final String? turnId;
  final int estimatedTokens;
  final String model;

  /// Host only ("api.example.com"), never the full path with ids.
  final String destination;

  final DateTime createdAt;

  static OutboundAudit fromRow(Row r) => OutboundAudit(
        id: r['id']! as String,
        storyId: r['story_id']! as String,
        providerId: r['provider_id']! as String,
        category: DataCategory.values.firstWhere(
          (DataCategory c) => c.name == r['category'],
          orElse: () => DataCategory.chat,
        ),
        turnId: strOrNull(r['turn_id']),
        estimatedTokens: intOr(r['estimated_tokens'], 0),
        model: (r['model'] as String?) ?? '',
        destination: (r['destination'] as String?) ?? '',
        createdAt: dtOf(r['created_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'story_id': storyId,
        'provider_id': providerId,
        'category': category.name,
        'turn_id': turnId,
        'estimated_tokens': estimatedTokens,
        'model': model,
        'destination': destination,
        'created_at': msOf(createdAt),
      };
}

Json _json(Object? v) {
  if (v is! String || v.isEmpty) return <String, Object?>{};
  try {
    final Object? d = jsonDecode(v);
    if (d is Map) return d.map((Object? k, Object? val) => MapEntry(k.toString(), val));
  } on FormatException {
    return <String, Object?>{};
  }
  return <String, Object?>{};
}

List<String> _strings(String raw) {
  try {
    final Object? v = jsonDecode(raw);
    if (v is List) return v.whereType<String>().toList(growable: false);
  } on FormatException {
    return const <String>[];
  }
  return const <String>[];
}

Map<String, String> _stringMap(Object? v) {
  if (v is! String || v.isEmpty) return const <String, String>{};
  try {
    final Object? d = jsonDecode(v);
    if (d is Map) {
      return d.map((Object? k, Object? val) => MapEntry(k.toString(), val.toString()));
    }
  } on FormatException {
    return const <String, String>{};
  }
  return const <String, String>{};
}
