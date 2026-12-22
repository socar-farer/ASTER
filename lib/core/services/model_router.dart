import '../domain/provider.dart';
import '../domain/story.dart';
import '../../data/adapters/text_generation.dart';
import 'app_runtime.dart';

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
