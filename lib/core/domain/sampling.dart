// Player-facing generation controls resolved against what the chosen provider
// actually accepts.
//
// Story settings store optimistic values (temperature up to 2, every penalty
// knob, stop sequences...). Wire protocols differ: Claude caps temperature at 1
// and has no penalty fields, Gemini caps temperature at 2 and clips top_p, and
// an OpenAI-compatible gateway may reject `min_p`. Resolving once here means
// send, retry and swipe-regenerate all produce the same truthful request, and
// the UI can explain exactly what will (or will not) be sent.
import 'dart:math' as math;

import 'provider.dart';
import 'story.dart';

/// Knobs whose resolved value may differ from what the story stores.
enum SamplingField {
  temperature,
  topP,
  frequencyPenalty,
  presencePenalty,
  minP,
  stopSequences,
  maxOutputTokens,
}

class SamplingPlan {
  const SamplingPlan({
    required this.temperature,
    required this.topP,
    required this.maxTokens,
    required this.frequencyPenalty,
    required this.presencePenalty,
    required this.minP,
    required this.stopSequences,
    required this.sendsTemperature,
    required this.sendsTopP,
    required this.sendsMaxCompletionTokens,
    required this.clamped,
    required this.disabled,
    required this.ignored,
  });

  final double temperature;
  final double topP;
  final int maxTokens;
  final double? frequencyPenalty;
  final double? presencePenalty;
  final double? minP;
  final List<String> stopSequences;

  /// Capability flags the adapters consult when building request bodies.
  final bool sendsTemperature;
  final bool sendsTopP;
  final bool sendsMaxCompletionTokens;

  /// Fields whose value was adjusted to fit the provider's valid range.
  final Set<SamplingField> clamped;

  /// Fields the provider does not accept at all.
  final Set<SamplingField> disabled;

  /// Fields the player configured to a non-default value but which will be
  /// omitted because the provider does not accept them.
  final Set<SamplingField> ignored;

  /// OpenAI/Gemini reject more than four stop sequences.
  static const int maxStopSequences = 4;

  static SamplingPlan resolve({
    required StorySettings settings,
    required ProviderCapabilities caps,
  }) {
    final Set<SamplingField> clamped = <SamplingField>{};
    final Set<SamplingField> disabled = <SamplingField>{};
    final Set<SamplingField> ignored = <SamplingField>{};
    const StorySettings defaults = StorySettings.defaults;

    final double maxTemperature =
        caps.maxTemperature > 0 ? math.min(caps.maxTemperature, 2.0) : 2.0;
    final double temperature = settings.temperature.clamp(0.0, maxTemperature).toDouble();
    if (temperature != settings.temperature) clamped.add(SamplingField.temperature);
    if (!caps.temperature) {
      disabled.add(SamplingField.temperature);
      if (settings.temperature != defaults.temperature) {
        ignored.add(SamplingField.temperature);
      }
    }

    final double topP = settings.topP.clamp(0.0, 1.0).toDouble();
    if (topP != settings.topP) clamped.add(SamplingField.topP);
    if (!caps.topP) {
      disabled.add(SamplingField.topP);
      if (settings.topP != defaults.topP) ignored.add(SamplingField.topP);
    }

    double? frequencyPenalty;
    if (settings.frequencyPenalty != 0) {
      final double v = settings.frequencyPenalty.clamp(-2.0, 2.0).toDouble();
      if (v != settings.frequencyPenalty) clamped.add(SamplingField.frequencyPenalty);
      if (caps.frequencyPenalty) {
        frequencyPenalty = v;
      } else {
        ignored.add(SamplingField.frequencyPenalty);
      }
    }
    if (!caps.frequencyPenalty) disabled.add(SamplingField.frequencyPenalty);

    double? presencePenalty;
    if (settings.presencePenalty != 0) {
      final double v = settings.presencePenalty.clamp(-2.0, 2.0).toDouble();
      if (v != settings.presencePenalty) clamped.add(SamplingField.presencePenalty);
      if (caps.presencePenalty) {
        presencePenalty = v;
      } else {
        ignored.add(SamplingField.presencePenalty);
      }
    }
    if (!caps.presencePenalty) disabled.add(SamplingField.presencePenalty);

    double? minP;
    if (settings.minP != 0) {
      final double v = settings.minP.clamp(0.0, 1.0).toDouble();
      if (v != settings.minP) clamped.add(SamplingField.minP);
      if (caps.minP) {
        minP = v;
      } else {
        ignored.add(SamplingField.minP);
      }
    }
    if (!caps.minP) disabled.add(SamplingField.minP);

    List<String> stops = <String>[];
    final Set<String> seen = <String>{};
    for (final String raw in settings.stopSequences) {
      // Keep whitespace exactly as configured: stop sequences such as "\nUser:"
      // or "\n\n" depend on it. Only empty strings are invalid.
      if (raw.isEmpty || !seen.add(raw)) continue;
      stops.add(raw);
    }
    if (stops.length > maxStopSequences) {
      stops = stops.take(maxStopSequences).toList(growable: false);
      clamped.add(SamplingField.stopSequences);
    }
    if (!caps.stopSequences) {
      disabled.add(SamplingField.stopSequences);
      if (stops.isNotEmpty) ignored.add(SamplingField.stopSequences);
      stops = const <String>[];
    }

    int maxTokens = settings.maxOutputTokens;
    if (maxTokens < 16) {
      maxTokens = 16;
      clamped.add(SamplingField.maxOutputTokens);
    } else if (maxTokens > 32000) {
      maxTokens = 32000;
      clamped.add(SamplingField.maxOutputTokens);
    }

    return SamplingPlan(
      temperature: temperature,
      topP: topP,
      maxTokens: maxTokens,
      frequencyPenalty: frequencyPenalty,
      presencePenalty: presencePenalty,
      minP: minP,
      stopSequences: stops,
      sendsTemperature: caps.temperature,
      sendsTopP: caps.topP,
      sendsMaxCompletionTokens: caps.maxCompletionTokens,
      clamped: clamped,
      disabled: disabled,
      ignored: ignored,
    );
  }

  /// Input budget after both the story budget and the provider's context
  /// window are honoured; 0 means "no provider window limit".
  static int effectiveContextBudget(
    StorySettings settings, {
    required int providerContextWindow,
  }) {
    // Windows below the compiler's 200-token floor are unusable: keep the
    // story budget so the hard BudgetExceededException explains the bad config
    // instead of silently sending a prompt shaped around a 60-token window.
    if (providerContextWindow < 200) return settings.maxContextTokens;
    return math.min(settings.maxContextTokens, providerContextWindow);
  }

  /// Budget used for an actual turn.
  ///
  /// [ContextBudgetMode.auto] follows the selected provider's context window
  /// (the compiler still subtracts the reserved reply tokens), so a 128k model
  /// is not silently capped at the 6000-token manual default. [manual] keeps
  /// the historical min(configured, window) behaviour.
  static int resolveContextBudget(
    StorySettings settings, {
    required int providerContextWindow,
  }) {
    if (providerContextWindow < 200) return settings.maxContextTokens;
    if (settings.contextMode == ContextBudgetMode.auto) {
      // Never shrink below the explicit setting if the provider reports a
      // smaller window than the user asked for; the window is the hard cap.
      return math.max(200, providerContextWindow);
    }
    return math.min(settings.maxContextTokens, providerContextWindow);
  }

  /// The output reservation can never be smaller than the reply limit, or a
  /// large reply limit would silently overrun the budget. Both sides are
  /// clamped so corrupt/imported values cannot produce a negative or absurd
  /// reservation that starves the input budget.
  static int effectiveReservedOutputTokens(StorySettings settings) {
    final int reply = settings.maxOutputTokens.clamp(16, 32000);
    final int reserve = settings.reservedOutputTokens.clamp(0, 32000);
    return math.max(reserve, reply);
  }
}
