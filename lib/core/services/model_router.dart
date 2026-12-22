import '../domain/provider.dart';
import '../domain/story.dart';
import '../failures.dart';
import '../text/token_estimator.dart';
import '../../data/adapters/text_generation.dart';
import 'app_runtime.dart';
import 'authorization.dart' show sanitizeDestination;

/// Logical task a model call serves. Routing is deterministic and never adds
/// an extra call: a task maps to exactly one primary route (plus an optional
/// explicitly configured fallback).
enum ModelTask { prose, utilityExtract, summary, outline, critic, director, imagePrompt }

/// Resolved provider/model pair for one task.
class ModelRoute {
  const ModelRoute({
    required this.task,
    required this.provider,
    required this.model,
    this.isUtility = false,
    this.isFallback = false,
    this.maxTokens,
    this.temperature,
    this.fallbackProvider,
    this.fallbackModel,
    this.notes = const <String>[],
  });

  final ModelTask task;
  final ProviderProfile provider;
  final String model;
  final bool isUtility;
  final bool isFallback;
  final int? maxTokens;
  final double? temperature;
  final ProviderProfile? fallbackProvider;
  final String? fallbackModel;
  final List<String> notes;

  bool get hasFallback => fallbackProvider != null && fallbackModel != null;
}

/// Lightweight task router over the existing main/utility provider settings.
///
/// * `prose` always uses the story's main text provider.
/// * extraction/summary/outline/imagePrompt prefer the utility model when the
///   reader enabled one, otherwise fall back to the main model.
/// * `critic` only routes when a usable utility model exists; otherwise it is
///   disabled (never silently spends the main model on an optional reviewer).
class ModelRouter {
  ModelRouter(this.runtime);

  final AppRuntime runtime;

  ProviderProfile? utilityProvider(StorySettings s) {
    if (!s.useUtilityModel) return null;
    final String? id = s.utilityProviderId;
    if (id == null || id.isEmpty) return null;
    final ProviderProfile? p = runtime.providers.byId(id);
    if (p == null || !p.enabled || !p.kind.isTextKind || !p.capabilities.text) {
      return null;
    }
    return p;
  }

  ProviderProfile? fallbackProvider(StorySettings s) {
    final String? id = s.fallbackProviderId;
    if (id == null || id.isEmpty) return null;
    final ProviderProfile? p = runtime.providers.byId(id);
    if (p == null || !p.enabled || !p.kind.isTextKind || !p.capabilities.text) {
      return null;
    }
    return p;
  }

  ModelRoute? route(
    StorySettings settings,
    ModelTask task, {
    int? maxTokens,
    double? temperature,
  }) {
    final ProviderProfile? utility = utilityProvider(settings);
    ProviderProfile primary;
    String model;
    bool isUtility = false;
    switch (task) {
      case ModelTask.prose:
        primary = runtime.requireTextProvider(settings);
        model = settings.modelId ?? primary.defaultModel;
      case ModelTask.utilityExtract:
      case ModelTask.summary:
      case ModelTask.outline:
      case ModelTask.imagePrompt:
        if (utility != null) {
          primary = utility;
          model = settings.utilityModelId ?? utility.defaultModel;
          isUtility = true;
        } else {
          primary = runtime.requireTextProvider(settings);
          model = settings.modelId ?? primary.defaultModel;
        }
      case ModelTask.critic:
      case ModelTask.director:
        if (utility == null) return null;
        primary = utility;
        model = settings.utilityModelId ?? utility.defaultModel;
        isUtility = true;
    }
    final ProviderProfile? fallback = fallbackProvider(settings);
    final bool fallbackUsable = fallback != null && fallback.id != primary.id;
    final String fallbackModel = fallbackUsable
        ? (settings.fallbackModelId ?? fallback.defaultModel)
        : '';
    return ModelRoute(
      task: task,
      provider: primary,
      model: model,
      isUtility: isUtility,
      maxTokens: maxTokens,
      temperature: temperature,
      fallbackProvider: fallbackUsable ? fallback : null,
      fallbackModel: fallbackUsable ? fallbackModel : null,
      notes: <String>[
        if (utility == null && task != ModelTask.prose) 'utility model not configured; using main model',
        if (fallbackUsable) 'fallback provider configured: ${fallback.name}',
      ],
    );
  }

  /// Builds a [GenerationRequest] that only sends sampling knobs the endpoint
  /// actually supports. Unsupported parameters are omitted, never faked.
  GenerationRequest buildRequest({
    required ModelRoute route,
    required List<ChatMessage> messages,
    required int maxTokens,
    required bool stream,
    double temperature = 0.7,
    double topP = 0.95,
    List<String> stop = const <String>[],
    double frequencyPenalty = 0,
    double presencePenalty = 0,
    double minP = 0,
  }) {
    final ProviderCapabilities caps = route.provider.capabilities;
    return GenerationRequest(
      model: route.model,
      messages: messages,
      temperature: caps.temperature
          ? temperature.clamp(0.0, caps.maxTemperature).toDouble()
          : 1.0,
      topP: caps.topP ? topP : 1.0,
      maxTokens: maxTokens,
      stream: stream,
      stop: caps.stopSequences ? stop : const <String>[],
      frequencyPenalty: caps.frequencyPenalty ? frequencyPenalty : null,
      presencePenalty: caps.presencePenalty ? presencePenalty : null,
      minP: caps.minP ? minP : null,
    );
  }

  /// Runs a non-streaming completion with authorization, audit and optional
  /// explicit fallback. Each attempted provider is audited with its real model
  /// and destination; a fallback is only tried when configured, allowed and
  /// after the primary failed (never silent — it is logged).
  Future<({GenerationResult result, ModelRoute route, bool usedFallback})> completeWithFallback({
    required StorySettings settings,
    required ModelTask task,
    required String storyId,
    required DataCategory category,
    required List<ChatMessage> messages,
    required int maxTokens,
    double temperature = 0.7,
    double topP = 0.95,
    List<String> stop = const <String>[],
    double frequencyPenalty = 0,
    double presencePenalty = 0,
    double minP = 0,
    Duration? timeout,
  }) async {
    final List<ModelRoute> routes = candidates(
      settings,
      task,
      maxTokens: maxTokens,
      temperature: temperature,
    );
    if (routes.isEmpty) {
      throw AppException(FailureKind.notConfigured, 'no model route available for ${task.name}');
    }
    Object? lastError;
    for (int i = 0; i < routes.length; i += 1) {
      final ModelRoute route = routes[i];
      final ProviderProfile provider = route.provider;
      try {
        runtime.auth.assertAllowed(
          storyId: storyId,
          providerId: provider.id,
          category: category,
        );
      } on Object catch (e) {
        lastError = e;
        if (i + 1 < routes.length) {
          runtime.log.warn('router', '${task.name} route ${provider.name} not allowed; trying fallback');
          continue;
        }
        rethrow;
      }
      final GenerationRequest request = buildRequest(
        route: route,
        messages: messages,
        maxTokens: maxTokens,
        stream: false,
        temperature: temperature,
        topP: topP,
        stop: stop,
        frequencyPenalty: frequencyPenalty,
        presencePenalty: presencePenalty,
        minP: minP,
      );
      runtime.auth.record(
        id: runtime.newId(),
        storyId: storyId,
        providerId: provider.id,
        category: category,
        destination: sanitizeDestination(provider.baseUrl),
        model: route.model,
        estimatedTokens: const TokenEstimator()
                .estimate(messages.map((ChatMessage m) => m.content).join('\n')) +
            maxTokens,
        at: runtime.clock.nowUtc(),
      );
      try {
        Future<GenerationResult> pending = runtime.textAdapter(provider).complete(request);
        if (timeout != null) pending = pending.timeout(timeout);
        final GenerationResult result = await pending;
        if (i > 0) {
          runtime.log.warn('router', 'fallback ${provider.name}/${route.model} used for ${task.name}');
        }
        return (result: result, route: route, usedFallback: i > 0);
      } on Object catch (e) {
        lastError = e;
        if (i + 1 < routes.length) {
          runtime.log.warn('router', 'primary ${task.name} route failed; trying fallback');
          continue;
        }
        rethrow;
      }
    }
    throw lastError is AppException
        ? lastError
        : AppException(FailureKind.server, '$lastError');
  }

  /// All routes to try for a task: primary first, then the explicit fallback.
  List<ModelRoute> candidates(
    StorySettings settings,
    ModelTask task, {
    int? maxTokens,
    double? temperature,
  }) {
    final ModelRoute? primary = route(settings, task, maxTokens: maxTokens, temperature: temperature);
    if (primary == null) return const <ModelRoute>[];
    final List<ModelRoute> out = <ModelRoute>[primary];
    final ProviderProfile? fb = primary.fallbackProvider;
    final String? fbModel = primary.fallbackModel;
    if (fb != null && fbModel != null) {
      out.add(ModelRoute(
        task: task,
        provider: fb,
        model: fbModel,
        isFallback: true,
        maxTokens: maxTokens,
        temperature: temperature,
      ));
    }
    return out;
  }
}
