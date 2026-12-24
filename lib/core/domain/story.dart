import 'dart:convert';

import 'common.dart';
import 'story_state.dart' show normalizePath, validatePath;

/// How a status-bar field should be presented and edited.
///
/// Stored as an optional string in `stories.settings` JSON; unknown values fall
/// back to [auto] so old JSON and hand-edited settings never break the bar.
enum StatusBarDisplay { auto, number, progress, boolean, choice, list, text }

StatusBarDisplay _statusDisplayFrom(Object? raw) => StatusBarDisplay.values
    .firstWhere((StatusBarDisplay d) => d.name == raw, orElse: () => StatusBarDisplay.auto);

/// One field rendered by the in-chat status bar.
///
/// The bar is a view over [StoryState]: [path] is the canonical dotted path the
/// model patches and the user edits, so the bar never drifts from the truth the
/// narrator sees. [label] is purely the reader-facing name.
class StatusBarItem {
  const StatusBarItem({
    required this.label,
    required this.path,
    this.characterId,
    this.display = StatusBarDisplay.auto,
    this.min,
    this.max,
    this.step,
    this.options = const <String>[],
    this.pinned = false,
  });

  final String label;

  /// Canonical dotted state path. When [characterId] is set, `{characterId}`
  /// is substituted with the bound character before reading/writing state
  /// (e.g. `characters.{characterId}.affection`).
  final String path;

  /// Null = story-level field. Non-null = rendered only while that character is
  /// the active speaker (or selected in the sheet).
  final String? characterId;

  /// Optional presentation metadata. All defaults keep legacy JSON byte-stable.
  final StatusBarDisplay display;
  final double? min;
  final double? max;
  final double? step;
  final List<String> options;
  final bool pinned;

  bool get isCharacterBound => characterId != null && characterId!.isNotEmpty;
  bool get hasTemplate => path.contains('{characterId}');

  /// Concrete state path for [characterId].
  String resolvePath([String? characterId]) {
    final String id = characterId ?? this.characterId ?? '';
    final String substituted = path.replaceAll('{characterId}', id);
    return normalizePath(substituted);
  }

  StatusBarItem copyWith({
    String? label,
    String? path,
    String? characterId,
    bool clearCharacter = false,
    StatusBarDisplay? display,
    double? min,
    double? max,
    double? step,
    bool clearMin = false,
    bool clearMax = false,
    bool clearStep = false,
    List<String>? options,
    bool? pinned,
  }) =>
      StatusBarItem(
        label: label ?? this.label,
        path: path ?? this.path,
        characterId: clearCharacter ? null : (characterId ?? this.characterId),
        display: display ?? this.display,
        min: clearMin ? null : (min ?? this.min),
        max: clearMax ? null : (max ?? this.max),
        step: clearStep ? null : (step ?? this.step),
        options: options ?? this.options,
        pinned: pinned ?? this.pinned,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'label': label,
        'path': path,
        if (characterId != null) 'characterId': characterId,
        if (display != StatusBarDisplay.auto) 'display': display.name,
        if (min != null) 'min': min,
        if (max != null) 'max': max,
        if (step != null) 'step': step,
        if (options.isNotEmpty) 'options': options,
        if (pinned) 'pinned': true,
      };

  static StatusBarItem? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String label = ((raw['label'] ?? '') as Object).toString().trim();
    final String rawPath = ((raw['path'] ?? '') as Object).toString().trim();
    final String path = normalizePath(rawPath);
    final String charId = ((raw['characterId'] ?? '') as Object).toString().trim();
    if (path.isEmpty) return null;
    // `{characterId}` itself is not a valid path segment; validate the template
    // after substituting a placeholder so templates survive a JSON round-trip.
    final String probe = normalizePath(path.replaceAll('{characterId}', 'placeholder'));
    if (validatePath(probe) != null) return null;
    double? optNum(Object? v) =>
        v is num ? v.toDouble() : (v is String ? double.tryParse(v) : null);
    final List<String> options = raw['options'] is List
        ? (raw['options']! as List)
            .map((Object? e) => e?.toString().trim() ?? '')
            .where((String e) => e.isNotEmpty)
            .toList(growable: false)
        : const <String>[];
    return StatusBarItem(
      label: label.isEmpty ? path : label,
      path: path,
      characterId: charId.isEmpty ? null : charId,
      display: _statusDisplayFrom(raw['display']),
      min: optNum(raw['min']),
      max: optNum(raw['max']),
      step: optNum(raw['step']),
      options: options,
      pinned: raw['pinned'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is StatusBarItem &&
      other.label == label &&
      other.path == path &&
      other.characterId == characterId &&
      other.display == display &&
      other.min == min &&
      other.max == max &&
      other.step == step &&
      other.pinned == pinned &&
      _sameStrings(other.options, options);

  @override
  int get hashCode => Object.hash(
        label,
        path,
        characterId,
        display,
        min,
        max,
        step,
        pinned,
        Object.hashAll(options),
      );

  static bool _sameStrings(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i += 1) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// Built-in fields used until the reader customises the bar.
///
/// They match the demo world's bootstrap state (`scene.location/time/weather`),
/// so a fresh install shows a useful bar immediately.
const List<StatusBarItem> kDefaultStatusBarItems = <StatusBarItem>[
  StatusBarItem(label: '地点', path: 'scene.location'),
  StatusBarItem(label: '时间', path: 'scene.time'),
  StatusBarItem(label: '天气', path: 'scene.weather'),
];

/// Per-story generation defaults. Stored as one JSON column so adding a knob
/// never needs a migration.
class StorySettings {
  const StorySettings({
    this.maxContextTokens = 6000,
    this.reservedOutputTokens = 900,
    this.temperature = 0.9,
    this.topP = 0.95,
    this.maxOutputTokens = 900,
    this.suggestionsEnabled = true,
    this.suggestionCount = 3,
    this.autoContinue = false,
    this.narratorVoice = NarratorVoice.secondPerson,
    this.memoryRecallLimit = 12,
    this.summarizeEveryTurns = 12,
    this.allowModelStateWrites = true,
    this.autoImagePrompt = false,
    this.streamingEnabled = true,
    this.styleProfileId,
    this.narratorCharacterId,
    this.stateWriteMode = StateWriteMode.autoCommit,
    this.regexEnabled = true,
    this.lorebookScanDepth = 4,
    this.providerId,
    this.modelId,
    this.chatBackgroundPath,
    this.chatBackgroundOpacity = 0.18,
    this.frequencyPenalty = 0,
    this.presencePenalty = 0,
    this.minP = 0,
    this.stopSequences = const <String>[],
    this.utilityProviderId,
    this.utilityModelId,
    this.useUtilityModel = false,
    this.greetings = const <String>[],
    this.scrollAvg = true,
    this.narrationFontScale = 1.0,
    this.narrationLineHeight = 1.9,
    this.narrationParagraphSpacing = 1.0,
    this.readingTheme = 0,
    this.pacing = 5,
    this.groupMaxSpeakers = 3,
    this.statusBarEnabled = true,
    this.statusBarItems = const <StatusBarItem>[],
    this.statusBarItemsCustomized = false,
    this.contextMode = ContextBudgetMode.auto,
    this.transcriptReserveRatio = 0.4,
    this.memoryBudgetRatio = 0.2,
    this.loreBudgetRatio = 0.2,
    this.pluginBudgetRatio = 0.12,
    this.awayCharacterIds = const <String>[],
    this.lorebookScanState = true,
    this.characterIntakeMode = CharacterIntakeMode.ask,
    this.enableCritic = false,
    this.enableDirector = false,
    this.contextLayoutMode = ContextLayoutMode.defaultLayout,
    this.fallbackProviderId,
    this.fallbackModelId,
    this.dailyTokenBudget = 0,
    this.promptMode = PromptMode.asterEnhanced,
    this.activePresetId,
    this.autoSwitchNewSwipe = true,
    this.extraBody = const <String, Object?>{},
    this.reasoningEffort,
    this.primaryCharacterId,
    this.pinnedSpeakerId,
    this.povCharacterId,
    this.outlineCompliance = 'guided',
    this.outlineAdvanced = const <String, Object?>{
      'autoCompleteLowRisk': false,
      'remindOnOverdue': true,
      'rhythmHintEnabled': true,
    },
    this.pacingStyle = 'balanced',
    this.bannedPhraseScope = 'story',
    this.suggestionsMode = 'auto',
    this.stateCardMappings = const <Json>[],
    this.cardSystemPromptMode = 'mergeWithMain',
    this.authorNoteRole = 'system',
    this.authorNoteDepth = 4,
    this.prefillPolicy = 'mapAssistant',
    this.extraSettings = const <String, Object?>{},
    this.samplingSourceLabel = '',
    this.samplingPresetSnapshot = const <String, Object?>{},
  });

  final int maxContextTokens;

  /// Headroom kept for the reply so the prompt never squeezes the output.
  final int reservedOutputTokens;

  final double temperature;
  final double topP;
  final int maxOutputTokens;

  /// Whether to precompute tappable "what could I say" options.
  final bool suggestionsEnabled;
  final int suggestionCount;

  final bool autoContinue;

  /// Narrator addressing: second person ("you") or third person.
  final NarratorVoice narratorVoice;

  final int memoryRecallLimit;
  final int summarizeEveryTurns;

  /// When false, model state patches are recorded but never applied.
  final bool allowModelStateWrites;

  final bool autoImagePrompt;
  final bool streamingEnabled;
  final String? styleProfileId;
  final String? narratorCharacterId;
  final StateWriteMode stateWriteMode;
  final bool regexEnabled;

  /// How many recent messages the keyword lorebook scanner inspects.
  final int lorebookScanDepth;

  /// Last used provider/model so a story reopens where it left off.
  final String? providerId;
  final String? modelId;

  /// Art used behind the transcript: an asset key, an absolute file path, or
  /// null for the plain surface colour.
  final String? chatBackgroundPath;

  /// 0..1 strength of the background image; low keeps text readable.
  final double chatBackgroundOpacity;

  /// Advanced sampling knobs. Anything the provider does not support is simply
  /// omitted from the request body rather than sent as a default.
  final double frequencyPenalty;
  final double presencePenalty;
  final double minP;
  final List<String> stopSequences;

  /// Utility (secondary) model used for state extraction, summaries and style
  /// extraction. When [useUtilityModel] is false everything goes to the main
  /// model, which is the zero-configuration path.
  final String? utilityProviderId;
  final String? utilityModelId;
  final bool useUtilityModel;

  /// Alternate greetings. The first usable one seeds a new story's first
  /// message; the play screen lets the reader swipe between them.
  final List<String> greetings;

  /// Reading presentation: scroll-AVG (narration + speech cards) versus the
  /// classic chat bubbles. Purely visual, so it can be flipped at any time.
  final bool scrollAvg;
  final double narrationFontScale;
  final double narrationLineHeight;
  final double narrationParagraphSpacing;
  final int readingTheme;

  /// How fast the narrator pushes the plot, 1 (slow burn) .. 10 (fast forward).
  /// With an outline this controls how quickly nodes complete; without one it
  /// still steers overall scene pacing. 5 is the neutral default and adds no
  /// prompt text at all.
  final int pacing;

  /// How many characters speak in one group-chat beat (1..4).
  final int groupMaxSpeakers;

  /// Maximum number of speakers one group-chat beat may contain.
  static const int maxGroupSpeakersCap = 4;

  /// Whether the in-chat status bar is shown. Optional per story.
  final bool statusBarEnabled;

  /// Reader-defined fields for the status bar. Meaningful only once
  /// [statusBarItemsCustomized] is true, so an explicitly empty list is
  /// distinguishable from "never edited, use defaults".
  final List<StatusBarItem> statusBarItems;
  final bool statusBarItemsCustomized;

  /// Fields actually shown in the bar.
  List<StatusBarItem> get effectiveStatusBarItems =>
      statusBarItemsCustomized ? statusBarItems : kDefaultStatusBarItems;

  static const int maxStatusBarItems = 12;

  /// How the effective input budget is derived. [auto] follows the selected
  /// provider's `contextWindow` (minus reply reservation) and only uses
  /// [maxContextTokens] as a manual cap; [manual] keeps the historical
  /// `min(maxContextTokens, contextWindow)` behaviour.
  final ContextBudgetMode contextMode;

  /// Share of the input budget reserved for the recent transcript so memory /
  /// lore / plugin blocks can never evict the whole conversation.
  final double transcriptReserveRatio;

  /// Per-category caps as a share of the input budget (0 disables the cap).
  final double memoryBudgetRatio;
  final double loreBudgetRatio;
  final double pluginBudgetRatio;

  /// Characters the reader marked as off stage. Persisted with the story so the
  /// compiler can exclude their private memories/knowledge and mark them in
  /// the cast block.
  final List<String> awayCharacterIds;

  /// Whether the lorebook scanner also looks at the current state snapshot,
  /// scene location and present character names (not just recent messages).
  final bool lorebookScanState;

  /// How AI-proposed cast members are handled: ignore, ask (pending card) or
  /// auto-add after deterministic validation. Defaults to [ask].
  final CharacterIntakeMode characterIntakeMode;

  /// Optional LLM continuity critic. Deterministic checks always run locally;
  /// turning this on only adds an expert-mode utility-model review.
  final bool enableCritic;

  /// Optional LLM scene director for group chat. Default off; only uses the
  /// utility model and always falls back to the deterministic SceneManager.
  final bool enableDirector;

  /// Context layout mode. [defaultLayout] preserves the historical prefix
  /// byte-for-byte; [cacheFriendly] only changes bookkeeping today.
  final ContextLayoutMode contextLayoutMode;

  /// Optional fallback provider/model used when the primary fails and the
  /// reader explicitly configured one. Never switched silently.
  final String? fallbackProviderId;
  final String? fallbackModelId;

  /// Optional story-level daily token budget (prompt + completion), 0 = off.
  /// Exceeding it fails the turn loudly instead of silently stopping.
  final int dailyTokenBudget;

  /// Prompt assembly mode; [PromptMode.asterEnhanced] preserves existing prompts.
  final PromptMode promptMode;
  final String? activePresetId;
  final bool autoSwitchNewSwipe;
  final Json extraBody;
  final String? reasoningEffort;
  final String? primaryCharacterId;
  final String? pinnedSpeakerId;
  final String? povCharacterId;
  final String outlineCompliance;
  final Json outlineAdvanced;
  final String pacingStyle;
  final String bannedPhraseScope;
  final String suggestionsMode;

  /// Custom status-card mappings. Kept here in `stories.settings` JSON instead of
  /// a dedicated table so mappings share the story's settings lifecycle.
  final List<Json> stateCardMappings;

  final String cardSystemPromptMode;
  final String authorNoteRole;
  final int authorNoteDepth;
  final String prefillPolicy;

  /// Unknown JSON keys preserved verbatim so newer settings round-trip.
  final Json extraSettings;

  /// Source label for preset-applied sampling values (empty = manual/default).
  final String samplingSourceLabel;

  /// Last applied preset sampling snapshot used for provenance display/restore.
  final Map<String, Object?> samplingPresetSnapshot;

  double get effectiveTranscriptReserveRatio => transcriptReserveRatio.clamp(0.0, 0.8).toDouble();

  static const StorySettings defaults = StorySettings();

  StorySettings copyWith({
    int? maxContextTokens,
    int? reservedOutputTokens,
    double? temperature,
    double? topP,
    int? maxOutputTokens,
    bool? suggestionsEnabled,
    int? suggestionCount,
    bool? autoContinue,
    NarratorVoice? narratorVoice,
    int? memoryRecallLimit,
    int? summarizeEveryTurns,
    bool? allowModelStateWrites,
    bool? autoImagePrompt,
    bool? streamingEnabled,
    String? styleProfileId,
    String? narratorCharacterId,
    bool clearNarratorCharacter = false,
    StateWriteMode? stateWriteMode,
    bool? regexEnabled,
    int? lorebookScanDepth,
    String? providerId,
    bool clearProviderId = false,
    String? modelId,
    bool clearModelId = false,
    String? chatBackgroundPath,
    bool clearChatBackground = false,
    double? chatBackgroundOpacity,
    double? frequencyPenalty,
    double? presencePenalty,
    double? minP,
    List<String>? stopSequences,
    String? utilityProviderId,
    String? utilityModelId,
    bool clearUtilityProvider = false,
    bool clearUtilityModelId = false,
    bool? useUtilityModel,
    List<String>? greetings,
    bool? scrollAvg,
    double? narrationFontScale,
    double? narrationLineHeight,
    double? narrationParagraphSpacing,
    int? readingTheme,
    int? pacing,
    int? groupMaxSpeakers,
    bool? statusBarEnabled,
    List<StatusBarItem>? statusBarItems,
    bool? statusBarItemsCustomized,
    ContextBudgetMode? contextMode,
    double? transcriptReserveRatio,
    double? memoryBudgetRatio,
    double? loreBudgetRatio,
    double? pluginBudgetRatio,
    List<String>? awayCharacterIds,
    bool? lorebookScanState,
    CharacterIntakeMode? characterIntakeMode,
    bool? enableCritic,
    bool? enableDirector,
    ContextLayoutMode? contextLayoutMode,
    String? fallbackProviderId,
    String? fallbackModelId,
    bool clearFallbackProvider = false,
    bool clearFallbackModel = false,
    int? dailyTokenBudget,
    PromptMode? promptMode,
    String? activePresetId,
    bool clearActivePresetId = false,
    bool? autoSwitchNewSwipe,
    Json? extraBody,
    String? reasoningEffort,
    bool clearReasoningEffort = false,
    String? primaryCharacterId,
    bool clearPrimaryCharacterId = false,
    String? pinnedSpeakerId,
    bool clearPinnedSpeakerId = false,
    String? povCharacterId,
    bool clearPovCharacterId = false,
    String? outlineCompliance,
    Json? outlineAdvanced,
    String? pacingStyle,
    String? bannedPhraseScope,
    String? suggestionsMode,
    List<Json>? stateCardMappings,
    String? cardSystemPromptMode,
    String? authorNoteRole,
    int? authorNoteDepth,
    String? prefillPolicy,
    Json? extraSettings,
    String? samplingSourceLabel,
    Map<String, Object?>? samplingPresetSnapshot,
    bool clearSamplingSource = false,
  }) {
    return StorySettings(
      maxContextTokens: maxContextTokens ?? this.maxContextTokens,
      reservedOutputTokens: reservedOutputTokens ?? this.reservedOutputTokens,
      temperature: temperature ?? this.temperature,
      topP: topP ?? this.topP,
      maxOutputTokens: maxOutputTokens ?? this.maxOutputTokens,
      suggestionsEnabled: suggestionsEnabled ?? this.suggestionsEnabled,
      suggestionCount: suggestionCount ?? this.suggestionCount,
      autoContinue: autoContinue ?? this.autoContinue,
      narratorVoice: narratorVoice ?? this.narratorVoice,
      memoryRecallLimit: memoryRecallLimit ?? this.memoryRecallLimit,
      summarizeEveryTurns: summarizeEveryTurns ?? this.summarizeEveryTurns,
      allowModelStateWrites: allowModelStateWrites ?? this.allowModelStateWrites,
      autoImagePrompt: autoImagePrompt ?? this.autoImagePrompt,
      streamingEnabled: streamingEnabled ?? this.streamingEnabled,
      styleProfileId: styleProfileId ?? this.styleProfileId,
      narratorCharacterId:
          clearNarratorCharacter ? null : (narratorCharacterId ?? this.narratorCharacterId),
      stateWriteMode: stateWriteMode ?? this.stateWriteMode,
      regexEnabled: regexEnabled ?? this.regexEnabled,
      lorebookScanDepth: lorebookScanDepth ?? this.lorebookScanDepth,
      providerId: clearProviderId ? null : (providerId ?? this.providerId),
      modelId: clearModelId ? null : (modelId ?? this.modelId),
      chatBackgroundPath:
          clearChatBackground ? null : (chatBackgroundPath ?? this.chatBackgroundPath),
      chatBackgroundOpacity: chatBackgroundOpacity ?? this.chatBackgroundOpacity,
      frequencyPenalty: frequencyPenalty ?? this.frequencyPenalty,
      presencePenalty: presencePenalty ?? this.presencePenalty,
      minP: minP ?? this.minP,
      stopSequences: stopSequences ?? this.stopSequences,
      utilityProviderId:
          clearUtilityProvider ? null : (utilityProviderId ?? this.utilityProviderId),
      utilityModelId: clearUtilityProvider || clearUtilityModelId
          ? null
          : (utilityModelId ?? this.utilityModelId),
      useUtilityModel: useUtilityModel ?? this.useUtilityModel,
      greetings: greetings ?? this.greetings,
      scrollAvg: scrollAvg ?? this.scrollAvg,
      narrationFontScale: narrationFontScale ?? this.narrationFontScale,
      narrationLineHeight: narrationLineHeight ?? this.narrationLineHeight,
      narrationParagraphSpacing: narrationParagraphSpacing ?? this.narrationParagraphSpacing,
      readingTheme: readingTheme ?? this.readingTheme,
      pacing: pacing ?? this.pacing,
      groupMaxSpeakers: (groupMaxSpeakers ?? this.groupMaxSpeakers).clamp(1, maxGroupSpeakersCap),
      statusBarEnabled: statusBarEnabled ?? this.statusBarEnabled,
      statusBarItems: statusBarItems ?? this.statusBarItems,
      statusBarItemsCustomized: statusBarItemsCustomized ?? this.statusBarItemsCustomized,
      contextMode: contextMode ?? this.contextMode,
      transcriptReserveRatio: transcriptReserveRatio ?? this.transcriptReserveRatio,
      memoryBudgetRatio: memoryBudgetRatio ?? this.memoryBudgetRatio,
      loreBudgetRatio: loreBudgetRatio ?? this.loreBudgetRatio,
      pluginBudgetRatio: pluginBudgetRatio ?? this.pluginBudgetRatio,
      awayCharacterIds: awayCharacterIds ?? this.awayCharacterIds,
      lorebookScanState: lorebookScanState ?? this.lorebookScanState,
      characterIntakeMode: characterIntakeMode ?? this.characterIntakeMode,
      enableCritic: enableCritic ?? this.enableCritic,
      enableDirector: enableDirector ?? this.enableDirector,
      contextLayoutMode: contextLayoutMode ?? this.contextLayoutMode,
      fallbackProviderId:
          clearFallbackProvider ? null : (fallbackProviderId ?? this.fallbackProviderId),
      fallbackModelId: clearFallbackModel ? null : (fallbackModelId ?? this.fallbackModelId),
      dailyTokenBudget: (dailyTokenBudget ?? this.dailyTokenBudget).clamp(0, 100000000),
      promptMode: promptMode ?? this.promptMode,
      activePresetId: clearActivePresetId ? null : (activePresetId ?? this.activePresetId),
      autoSwitchNewSwipe: autoSwitchNewSwipe ?? this.autoSwitchNewSwipe,
      extraBody: extraBody ?? this.extraBody,
      reasoningEffort: clearReasoningEffort ? null : (reasoningEffort ?? this.reasoningEffort),
      primaryCharacterId:
          clearPrimaryCharacterId ? null : (primaryCharacterId ?? this.primaryCharacterId),
      pinnedSpeakerId: clearPinnedSpeakerId ? null : (pinnedSpeakerId ?? this.pinnedSpeakerId),
      povCharacterId: clearPovCharacterId ? null : (povCharacterId ?? this.povCharacterId),
      outlineCompliance: outlineCompliance ?? this.outlineCompliance,
      outlineAdvanced: outlineAdvanced ?? this.outlineAdvanced,
      pacingStyle: pacingStyle ?? this.pacingStyle,
      bannedPhraseScope: bannedPhraseScope ?? this.bannedPhraseScope,
      suggestionsMode: suggestionsMode ?? this.suggestionsMode,
      stateCardMappings: stateCardMappings ?? this.stateCardMappings,
      cardSystemPromptMode: cardSystemPromptMode ?? this.cardSystemPromptMode,
      authorNoteRole: authorNoteRole ?? this.authorNoteRole,
      authorNoteDepth: authorNoteDepth ?? this.authorNoteDepth,
      prefillPolicy: prefillPolicy ?? this.prefillPolicy,
      extraSettings: extraSettings ?? this.extraSettings,
      samplingSourceLabel:
          clearSamplingSource ? '' : (samplingSourceLabel ?? this.samplingSourceLabel),
      samplingPresetSnapshot: clearSamplingSource
          ? const <String, Object?>{}
          : (samplingPresetSnapshot ?? this.samplingPresetSnapshot),
    );
  }

  Json toJson() => <String, Object?>{
        ...extraSettings,
        'maxContextTokens': maxContextTokens,
        'reservedOutputTokens': reservedOutputTokens,
        'temperature': temperature,
        'topP': topP,
        'maxOutputTokens': maxOutputTokens,
        'suggestionsEnabled': suggestionsEnabled,
        'suggestionCount': suggestionCount,
        'autoContinue': autoContinue,
        'narratorVoice': narratorVoice.name,
        'memoryRecallLimit': memoryRecallLimit,
        'summarizeEveryTurns': summarizeEveryTurns,
        'allowModelStateWrites': allowModelStateWrites,
        'autoImagePrompt': autoImagePrompt,
        'streamingEnabled': streamingEnabled,
        'styleProfileId': styleProfileId,
        'narratorCharacterId': narratorCharacterId,
        'stateWriteMode': stateWriteMode.name,
        'regexEnabled': regexEnabled,
        'lorebookScanDepth': lorebookScanDepth,
        'providerId': providerId,
        'modelId': modelId,
        'chatBackgroundPath': chatBackgroundPath,
        'chatBackgroundOpacity': chatBackgroundOpacity,
        'frequencyPenalty': frequencyPenalty,
        'presencePenalty': presencePenalty,
        'minP': minP,
        'stopSequences': stopSequences,
        'utilityProviderId': utilityProviderId,
        'utilityModelId': utilityModelId,
        'useUtilityModel': useUtilityModel,
        'greetings': greetings,
        'scrollAvg': scrollAvg,
        'narrationFontScale': narrationFontScale,
        'narrationLineHeight': narrationLineHeight,
        'narrationParagraphSpacing': narrationParagraphSpacing,
        'readingTheme': readingTheme,
        'pacing': pacing,
        'groupMaxSpeakers': groupMaxSpeakers,
        'statusBarEnabled': statusBarEnabled,
        'statusBarItems':
            statusBarItems.map((StatusBarItem e) => e.toJson()).toList(growable: false),
        'statusBarItemsCustomized': statusBarItemsCustomized,
        'contextMode': contextMode.name,
        'transcriptReserveRatio': transcriptReserveRatio,
        'memoryBudgetRatio': memoryBudgetRatio,
        'loreBudgetRatio': loreBudgetRatio,
        'pluginBudgetRatio': pluginBudgetRatio,
        'awayCharacterIds': awayCharacterIds,
        'lorebookScanState': lorebookScanState,
        'characterIntakeMode': characterIntakeMode.name,
        'enableCritic': enableCritic,
        'enableDirector': enableDirector,
        'contextLayoutMode': contextLayoutMode.name,
        'fallbackProviderId': fallbackProviderId,
        'fallbackModelId': fallbackModelId,
        'dailyTokenBudget': dailyTokenBudget,
        'promptMode': promptMode.name,
        'activePresetId': activePresetId,
        'autoSwitchNewSwipe': autoSwitchNewSwipe,
        'extraBody': extraBody,
        'reasoningEffort': reasoningEffort,
        'primaryCharacterId': primaryCharacterId,
        'pinnedSpeakerId': pinnedSpeakerId,
        'povCharacterId': povCharacterId,
        'outlineCompliance': outlineCompliance,
        'outlineAdvanced': outlineAdvanced,
        'pacingStyle': pacingStyle,
        'bannedPhraseScope': bannedPhraseScope,
        'suggestionsMode': suggestionsMode,
        'stateCardMappings': stateCardMappings,
        'cardSystemPromptMode': cardSystemPromptMode,
        'authorNoteRole': authorNoteRole,
        'authorNoteDepth': authorNoteDepth,
        'prefillPolicy': prefillPolicy,
        'samplingSourceLabel': samplingSourceLabel,
        'samplingPresetSnapshot': samplingPresetSnapshot,
      };

  static const Set<String> _knownSettingKeys = <String>{
    'maxContextTokens',
    'reservedOutputTokens',
    'temperature',
    'topP',
    'maxOutputTokens',
    'suggestionsEnabled',
    'suggestionCount',
    'autoContinue',
    'narratorVoice',
    'memoryRecallLimit',
    'summarizeEveryTurns',
    'allowModelStateWrites',
    'autoImagePrompt',
    'streamingEnabled',
    'styleProfileId',
    'narratorCharacterId',
    'stateWriteMode',
    'regexEnabled',
    'lorebookScanDepth',
    'providerId',
    'modelId',
    'chatBackgroundPath',
    'chatBackgroundOpacity',
    'frequencyPenalty',
    'presencePenalty',
    'minP',
    'stopSequences',
    'utilityProviderId',
    'utilityModelId',
    'useUtilityModel',
    'greetings',
    'scrollAvg',
    'narrationFontScale',
    'narrationLineHeight',
    'narrationParagraphSpacing',
    'readingTheme',
    'pacing',
    'groupMaxSpeakers',
    'statusBarEnabled',
    'statusBarItems',
    'statusBarItemsCustomized',
    'contextMode',
    'transcriptReserveRatio',
    'memoryBudgetRatio',
    'loreBudgetRatio',
    'pluginBudgetRatio',
    'awayCharacterIds',
    'lorebookScanState',
    'characterIntakeMode',
    'enableCritic',
    'enableDirector',
    'contextLayoutMode',
    'fallbackProviderId',
    'fallbackModelId',
    'dailyTokenBudget',
    'promptMode',
    'activePresetId',
    'autoSwitchNewSwipe',
    'extraBody',
    'reasoningEffort',
    'primaryCharacterId',
    'pinnedSpeakerId',
    'povCharacterId',
    'outlineCompliance',
    'outlineAdvanced',
    'pacingStyle',
    'bannedPhraseScope',
    'suggestionsMode',
    'stateCardMappings',
    'cardSystemPromptMode',
    'authorNoteRole',
    'authorNoteDepth',
    'prefillPolicy',
    'samplingSourceLabel',
    'samplingPresetSnapshot',
  };

  static StorySettings fromJson(Json j) {
    if (j.isEmpty) return defaults;
    final StorySettings d = defaults;
    final Map<String, Object?> extra = <String, Object?>{
      for (final MapEntry<String, Object?> e in j.entries)
        if (!_knownSettingKeys.contains(e.key)) e.key: e.value,
    };
    return StorySettings(
      maxContextTokens: intOr(j['maxContextTokens'], d.maxContextTokens),
      reservedOutputTokens: intOr(j['reservedOutputTokens'], d.reservedOutputTokens),
      temperature:
          ((j['temperature'] as num?)?.toDouble() ?? d.temperature).clamp(0.0, 2.0).toDouble(),
      topP: ((j['topP'] as num?)?.toDouble() ?? d.topP).clamp(0.0, 1.0).toDouble(),
      maxOutputTokens: intOr(j['maxOutputTokens'], d.maxOutputTokens).clamp(16, 32000),
      suggestionsEnabled:
          j['suggestionsEnabled'] is bool ? j['suggestionsEnabled']! as bool : d.suggestionsEnabled,
      suggestionCount: intOr(j['suggestionCount'], d.suggestionCount).clamp(1, 4),
      autoContinue: j['autoContinue'] is bool ? j['autoContinue']! as bool : d.autoContinue,
      narratorVoice: NarratorVoice.values.firstWhere(
        (NarratorVoice v) => v.name == j['narratorVoice'],
        orElse: () => d.narratorVoice,
      ),
      memoryRecallLimit: intOr(j['memoryRecallLimit'], d.memoryRecallLimit),
      summarizeEveryTurns: intOr(j['summarizeEveryTurns'], d.summarizeEveryTurns),
      allowModelStateWrites: j['allowModelStateWrites'] is bool
          ? j['allowModelStateWrites']! as bool
          : d.allowModelStateWrites,
      autoImagePrompt:
          j['autoImagePrompt'] is bool ? j['autoImagePrompt']! as bool : d.autoImagePrompt,
      streamingEnabled:
          j['streamingEnabled'] is bool ? j['streamingEnabled']! as bool : d.streamingEnabled,
      styleProfileId: strOrNull(j['styleProfileId']),
      narratorCharacterId: strOrNull(j['narratorCharacterId']),
      stateWriteMode: StateWriteMode.values.firstWhere(
        (StateWriteMode v) => v.name == j['stateWriteMode'],
        orElse: () => d.stateWriteMode,
      ),
      regexEnabled: j['regexEnabled'] is bool ? j['regexEnabled']! as bool : d.regexEnabled,
      lorebookScanDepth: intOr(j['lorebookScanDepth'], d.lorebookScanDepth),
      providerId: strOrNull(j['providerId']),
      modelId: strOrNull(j['modelId']),
      chatBackgroundPath: strOrNull(j['chatBackgroundPath']),
      chatBackgroundOpacity:
          ((j['chatBackgroundOpacity'] as num?)?.toDouble() ?? d.chatBackgroundOpacity)
              .clamp(0.0, 1.0)
              .toDouble(),
      frequencyPenalty: ((j['frequencyPenalty'] as num?)?.toDouble() ?? d.frequencyPenalty)
          .clamp(-2.0, 2.0)
          .toDouble(),
      presencePenalty: ((j['presencePenalty'] as num?)?.toDouble() ?? d.presencePenalty)
          .clamp(-2.0, 2.0)
          .toDouble(),
      minP: ((j['minP'] as num?)?.toDouble() ?? d.minP).clamp(0.0, 1.0).toDouble(),
      stopSequences: stringsOf(j['stopSequences']),
      utilityProviderId: strOrNull(j['utilityProviderId']),
      utilityModelId: strOrNull(j['utilityModelId']),
      useUtilityModel:
          j['useUtilityModel'] is bool ? j['useUtilityModel']! as bool : d.useUtilityModel,
      greetings: stringsOf(j['greetings']),
      scrollAvg: j['scrollAvg'] is bool ? j['scrollAvg']! as bool : d.scrollAvg,
      narrationFontScale: ((j['narrationFontScale'] as num?)?.toDouble() ?? d.narrationFontScale)
          .clamp(0.8, 1.6)
          .toDouble(),
      narrationLineHeight: ((j['narrationLineHeight'] as num?)?.toDouble() ?? d.narrationLineHeight)
          .clamp(1.4, 2.6)
          .toDouble(),
      narrationParagraphSpacing:
          ((j['narrationParagraphSpacing'] as num?)?.toDouble() ?? d.narrationParagraphSpacing)
              .clamp(0.0, 2.0)
              .toDouble(),
      readingTheme: intOr(j['readingTheme'], d.readingTheme).clamp(0, 3),
      pacing: intOr(j['pacing'], d.pacing).clamp(1, 10),
      groupMaxSpeakers:
          intOr(j['groupMaxSpeakers'], d.groupMaxSpeakers).clamp(1, maxGroupSpeakersCap),
      statusBarEnabled:
          j['statusBarEnabled'] is bool ? j['statusBarEnabled']! as bool : d.statusBarEnabled,
      statusBarItems: _statusBarItemsFromJson(j['statusBarItems']),
      statusBarItemsCustomized:
          j['statusBarItemsCustomized'] is bool ? j['statusBarItemsCustomized']! as bool : false,
      contextMode: ContextBudgetMode.values.firstWhere(
        (ContextBudgetMode m) => m.name == j['contextMode'],
        orElse: () => d.contextMode,
      ),
      transcriptReserveRatio:
          ((j['transcriptReserveRatio'] as num?)?.toDouble() ?? d.transcriptReserveRatio)
              .clamp(0.0, 0.8)
              .toDouble(),
      memoryBudgetRatio: ((j['memoryBudgetRatio'] as num?)?.toDouble() ?? d.memoryBudgetRatio)
          .clamp(0.0, 0.6)
          .toDouble(),
      loreBudgetRatio: ((j['loreBudgetRatio'] as num?)?.toDouble() ?? d.loreBudgetRatio)
          .clamp(0.0, 0.6)
          .toDouble(),
      pluginBudgetRatio: ((j['pluginBudgetRatio'] as num?)?.toDouble() ?? d.pluginBudgetRatio)
          .clamp(0.0, 0.4)
          .toDouble(),
      awayCharacterIds: stringsOf(j['awayCharacterIds']),
      lorebookScanState:
          j['lorebookScanState'] is bool ? j['lorebookScanState']! as bool : d.lorebookScanState,
      characterIntakeMode: CharacterIntakeMode.values.firstWhere(
        (CharacterIntakeMode m) => m.name == j['characterIntakeMode'],
        orElse: () => d.characterIntakeMode,
      ),
      enableCritic: j['enableCritic'] is bool ? j['enableCritic']! as bool : d.enableCritic,
      enableDirector: j['enableDirector'] is bool ? j['enableDirector']! as bool : d.enableDirector,
      contextLayoutMode: ContextLayoutMode.values.firstWhere(
        (ContextLayoutMode m) => m.name == j['contextLayoutMode'],
        orElse: () => d.contextLayoutMode,
      ),
      fallbackProviderId: strOrNull(j['fallbackProviderId']),
      fallbackModelId: strOrNull(j['fallbackModelId']),
      dailyTokenBudget: intOr(j['dailyTokenBudget'], 0).clamp(0, 100000000),
      promptMode: PromptMode.values.firstWhere(
        (PromptMode v) => v.name == j['promptMode'],
        orElse: () => d.promptMode,
      ),
      activePresetId: strOrNull(j['activePresetId']),
      autoSwitchNewSwipe: _boolSetting(j['autoSwitchNewSwipe'], d.autoSwitchNewSwipe),
      extraBody: j['extraBody'] is Map ? _mapSetting(j['extraBody']) : d.extraBody,
      reasoningEffort: strOrNull(j['reasoningEffort']),
      primaryCharacterId: strOrNull(j['primaryCharacterId']),
      pinnedSpeakerId: strOrNull(j['pinnedSpeakerId']),
      povCharacterId: strOrNull(j['povCharacterId']),
      outlineCompliance: _strSetting(j['outlineCompliance'], d.outlineCompliance),
      outlineAdvanced:
          j['outlineAdvanced'] is Map ? _mapSetting(j['outlineAdvanced']) : d.outlineAdvanced,
      pacingStyle: _strSetting(j['pacingStyle'], d.pacingStyle),
      bannedPhraseScope: _strSetting(j['bannedPhraseScope'], d.bannedPhraseScope),
      suggestionsMode: _strSetting(j['suggestionsMode'], d.suggestionsMode),
      stateCardMappings: j['stateCardMappings'] is List
          ? _jsonListSetting(j['stateCardMappings'])
          : d.stateCardMappings,
      cardSystemPromptMode: _strSetting(j['cardSystemPromptMode'], d.cardSystemPromptMode),
      authorNoteRole: _strSetting(j['authorNoteRole'], d.authorNoteRole),
      authorNoteDepth: intOr(j['authorNoteDepth'], d.authorNoteDepth).clamp(0, 100),
      prefillPolicy: _strSetting(j['prefillPolicy'], d.prefillPolicy),
      extraSettings: extra,
      samplingSourceLabel: j['samplingSourceLabel'] is String
          ? j['samplingSourceLabel']! as String
          : d.samplingSourceLabel,
      samplingPresetSnapshot: j['samplingPresetSnapshot'] is Map
          ? _mapSetting(j['samplingPresetSnapshot'])
          : d.samplingPresetSnapshot,
    );
  }

  static List<StatusBarItem> _statusBarItemsFromJson(Object? raw) {
    if (raw is! List) return const <StatusBarItem>[];
    final List<StatusBarItem> out = <StatusBarItem>[];
    for (final Object? entry in raw) {
      final StatusBarItem? item = StatusBarItem.fromJson(entry);
      if (item == null) continue;
      if (out.any((StatusBarItem e) => e.path == item.path && e.characterId == item.characterId)) {
        continue;
      }
      out.add(item);
      if (out.length >= maxStatusBarItems) break;
    }
    return out;
  }
}

bool _boolSetting(Object? v, bool fallback) => v is bool ? v : fallback;

String _strSetting(Object? v, String fallback) => v is String && v.isNotEmpty ? v : fallback;

Json _mapSetting(Object? v) => v is Map
    ? v.map((Object? k, Object? val) => MapEntry<String, Object?>('$k', val))
    : const <String, Object?>{};

List<Json> _jsonListSetting(Object? v) {
  if (v is! List) return const <Json>[];
  return <Json>[
    for (final Object? e in v)
      if (e is Map) _mapSetting(e),
  ];
}

/// How the story derives its effective context budget.
enum ContextBudgetMode { auto, manual }

/// Prompt preset assembly strategy. Defaults to [asterEnhanced] (legacy behaviour).
enum PromptMode { tavernCompat, asterEnhanced }

enum NarratorVoice { secondPerson, thirdPerson }

/// Who decides when a model-proposed state patch lands.
enum StateWriteMode {
  /// Apply automatically after validation; the user can still revert.
  autoCommit,

  /// Queue the patch and wait for one-tap confirmation.
  confirm,

  /// Never write model-proposed state patches to the world state.
  off,
}

/// Lifecycle for AI-proposed cast members.
enum CharacterIntakeMode {
  /// Never ask the model for cast blocks and ignore any that appear.
  off,

  /// Validate and queue proposals; the reader accepts each one.
  ask,

  /// Explicitly opted-in auto-add after deterministic validation.
  auto,
}

/// Optional prompt layout profiles. The default keeps the historical prefix
/// byte-for-byte; cache-friendly is an opt-in bookkeeping mode.
enum ContextLayoutMode { defaultLayout, cacheFriendly }

class Story {
  const Story({
    required this.id,
    required this.worldId,
    required this.title,
    required this.personaId,
    required this.createdAt,
    required this.updatedAt,
    this.synopsis = '',
    this.activeBranchId,
    this.coverPath,
    this.status = EntityStatus.active,
    this.settings = StorySettings.defaults,
    this.lastPlayedAt,
  });

  final String id;
  final String worldId;
  final String title;
  final String personaId;
  final String synopsis;
  final String? activeBranchId;
  final String? coverPath;
  final EntityStatus status;
  final StorySettings settings;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? lastPlayedAt;

  Story copyWith({
    String? title,
    String? synopsis,
    String? personaId,
    String? activeBranchId,
    String? coverPath,
    EntityStatus? status,
    StorySettings? settings,
    DateTime? updatedAt,
    DateTime? lastPlayedAt,
  }) {
    return Story(
      id: id,
      worldId: worldId,
      title: title ?? this.title,
      personaId: personaId ?? this.personaId,
      synopsis: synopsis ?? this.synopsis,
      activeBranchId: activeBranchId ?? this.activeBranchId,
      coverPath: coverPath ?? this.coverPath,
      status: status ?? this.status,
      settings: settings ?? this.settings,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      lastPlayedAt: lastPlayedAt ?? this.lastPlayedAt,
    );
  }

  static Story fromRow(Row r) => Story(
        id: r['id']! as String,
        worldId: r['world_id']! as String,
        title: (r['title'] as String?) ?? '',
        personaId: (r['persona_id'] as String?) ?? '',
        synopsis: (r['synopsis'] as String?) ?? '',
        activeBranchId: strOrNull(r['active_branch_id']),
        coverPath: strOrNull(r['cover_path']),
        status: statusFrom(r['status'] as String?),
        settings: r['settings'] is String
            ? StorySettings.fromJson(_decode(r['settings']! as String))
            : StorySettings.defaults,
        createdAt: dtOf(r['created_at'] as int?),
        updatedAt: dtOf(r['updated_at'] as int?),
        lastPlayedAt: r['last_played_at'] == null ? null : dtOf(r['last_played_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'world_id': worldId,
        'title': title,
        'persona_id': personaId,
        'synopsis': synopsis,
        'active_branch_id': activeBranchId,
        'cover_path': coverPath,
        'status': kStatusName[status],
        'settings': jsonEncode(settings.toJson()),
        'created_at': msOf(createdAt),
        'updated_at': msOf(updatedAt),
        'last_played_at': lastPlayedAt == null ? null : msOf(lastPlayedAt!),
      };
}

/// A linear message timeline inside a story. Branches fork from a message, so
/// exploring an alternative never mutates history.
class Branch {
  const Branch({
    required this.id,
    required this.storyId,
    required this.name,
    required this.createdAt,
    this.parentBranchId,
    this.forkMessageId,
    this.headVersion = 0,
    this.headMessageId,
    this.isMain = false,
    this.archived = false,
  });

  final String id;
  final String storyId;
  final String name;
  final String? parentBranchId;

  /// The message in the parent branch this branch diverged after.
  final String? forkMessageId;

  /// Monotonic commit counter; the CAS token for turn commits.
  final int headVersion;

  final String? headMessageId;
  final bool isMain;
  final bool archived;
  final DateTime createdAt;

  Branch copyWith({
    String? name,
    int? headVersion,
    String? headMessageId,
    bool? archived,
    bool? isMain,
  }) {
    return Branch(
      id: id,
      storyId: storyId,
      name: name ?? this.name,
      parentBranchId: parentBranchId,
      forkMessageId: forkMessageId,
      headVersion: headVersion ?? this.headVersion,
      headMessageId: headMessageId ?? this.headMessageId,
      isMain: isMain ?? this.isMain,
      archived: archived ?? this.archived,
      createdAt: createdAt,
    );
  }

  static Branch fromRow(Row r) => Branch(
        id: r['id']! as String,
        storyId: r['story_id']! as String,
        name: (r['name'] as String?) ?? '',
        parentBranchId: strOrNull(r['parent_branch_id']),
        forkMessageId: strOrNull(r['fork_message_id']),
        headVersion: intOr(r['head_version'], 0),
        headMessageId: strOrNull(r['head_message_id']),
        isMain: intOr(r['is_main'], 0) != 0,
        archived: intOr(r['archived'], 0) != 0,
        createdAt: dtOf(r['created_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'story_id': storyId,
        'name': name,
        'parent_branch_id': parentBranchId,
        'fork_message_id': forkMessageId,
        'head_version': headVersion,
        'head_message_id': headMessageId,
        'is_main': isMain ? 1 : 0,
        'archived': archived ? 1 : 0,
        'created_at': msOf(createdAt),
      };
}

Json _decode(String raw) {
  try {
    final Object? v = jsonDecode(raw);
    if (v is Map) return v.map((Object? k, Object? val) => MapEntry(k.toString(), val));
  } on FormatException {
    return <String, Object?>{};
  }
  return <String, Object?>{};
}
