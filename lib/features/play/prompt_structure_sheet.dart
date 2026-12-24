import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../core/context/context_compiler.dart';
import '../../core/domain/preset.dart';
import '../../core/domain/sampling.dart';
import '../../core/domain/story.dart';
import '../../core/failures.dart';
import '../../core/logger.dart' show redact;
import '../../core/services/app_runtime.dart';
import '../../core/services/story_session.dart';
import '../../data/adapters/request_body_preview.dart';
import '../../l10n/strings.dart';

/// Opens the live Prompt structure sheet (zero-network local compile).
Future<void> showPromptStructureSheet(
  BuildContext context, {
  required String storyId,
  StorySession? session,
  String initialDraft = '',
  String? directorNote,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext sheetContext) {
      final double height = MediaQuery.sizeOf(sheetContext).height * 0.92;
      return SafeArea(
        child: SizedBox(
          height: height,
          child: PromptStructureSheet(
            storyId: storyId,
            session: session,
            initialDraft: initialDraft,
            directorNote: directorNote,
          ),
        ),
      );
    },
  );
}

/// Live, purely local view of what the compiler and wire adapter produce.
///
/// Temporary disables live only in [StorySession] memory (never preset files),
/// so real `send` honours them while app restart clears them.
class PromptStructureSheet extends ConsumerStatefulWidget {
  const PromptStructureSheet({
    super.key,
    required this.storyId,
    this.session,
    this.initialDraft = '',
    this.directorNote,
  });

  final String storyId;
  final StorySession? session;
  final String initialDraft;
  final String? directorNote;

  @override
  ConsumerState<PromptStructureSheet> createState() => _PromptStructureSheetState();
}

class _PromptStructureSheetState extends ConsumerState<PromptStructureSheet> {
  late final TextEditingController _draftController;
  late final StorySession _session;
  final Set<String> _expandedIds = <String>{};
  final Set<String> _ignoredMacros = <String>{};

  PromptPreviewBundle? _bundle;
  String? _errorMessage;
  Set<String> _tempDisabled = <String>{};

  @override
  void initState() {
    super.initState();
    _draftController = TextEditingController(text: widget.initialDraft);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    _session =
        widget.session ?? StorySession(runtime, story: story ?? (throw StateError('story missing')))
          ..load();
    _tempDisabled = Set<String>.of(_session.temporaryDisabledPresetIds);
    _ignoredLoreIds = Set<String>.of(_session.temporaryIgnoreLoreProbabilityIds);
    _recompute();
  }

  @override
  void dispose() {
    _draftController.dispose();
    super.dispose();
  }

  void _recompute() {
    try {
      final PromptPreviewBundle bundle = _session.previewBundle(
        _draftController.text,
        directorNote: widget.directorNote,
        disabledPresetBlockIds: _tempDisabled,
      );
      setState(() {
        _bundle = bundle;
        _errorMessage = null;
      });
    } on Object catch (e) {
      setState(() {
        _errorMessage = e is AppException ? e.message : '$e';
      });
    }
  }

  void _toggleTempDisable(String identifier, bool disable) {
    final Set<String> next = Set<String>.of(_tempDisabled);
    if (disable) {
      next.add(identifier);
    } else {
      next.remove(identifier);
    }
    _session.setTemporaryDisabledPresetIds(next);
    setState(() => _tempDisabled = next);
    _recompute();
  }

  void _restoreAllTempDisabled() {
    _session.setTemporaryDisabledPresetIds(<String>{});
    setState(() => _tempDisabled = <String>{});
    _recompute();
  }

  void _setPromptMode(PromptMode mode) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? fresh = runtime.stories.byId(widget.storyId);
    if (fresh == null) return;
    runtime.stories.updateSettings(
      widget.storyId,
      fresh.settings.copyWith(promptMode: mode),
    );
    ref.read(dataRevisionProvider.notifier).state++;
    _session.load();
    _recompute();
  }

  List<CompiledPromptItem> _rows(CompiledPrompt prompt) {
    if (prompt.items.isNotEmpty) return prompt.items;
    return <CompiledPromptItem>[
      for (int i = 0; i < prompt.messages.length; i += 1)
        CompiledPromptItem(
          identifier: 'msg_${i + 1}',
          label: prompt.messages[i].role,
          source: prompt.messages[i].role,
          kind: 'message',
          role: prompt.messages[i].role,
          text: prompt.messages[i].content,
          tokens: prompt.messages[i].content.length,
          decision: BlockDecision.kept,
          name: prompt.messages[i].name,
        ),
    ];
  }

  List<String> _unknownMacros(CompiledPrompt prompt) {
    final List<String> ordered = <String>[];
    final Set<String> seen = <String>{};
    final snapshot = prompt.macroSnapshot;
    if (snapshot != null) {
      for (final item in snapshot.unknownMacros) {
        if (!_ignoredMacros.contains(item.token) && seen.add(item.token)) {
          ordered.add(item.token);
        }
      }
    }
    // Fallback scan also catches unknown macros in legacy rows.
    final RegExp pattern = RegExp(r'\{\{\s*([^{}]+?)\s*\}\}');
    for (final CompiledPromptItem row in prompt.items) {
      if (row.decision != BlockDecision.kept && row.decision != BlockDecision.trimmed) {
        continue;
      }
      for (final RegExpMatch m in pattern.allMatches(row.text)) {
        final String token = m.group(0)!;
        final String inner = (m.group(1) ?? '').trim();
        final String base = inner.split(':').first.trim().toLowerCase();
        if (<String>{'char', 'user', 'world', 'persona', 'time', 'date'}.contains(base)) continue;
        if (!_ignoredMacros.contains(token) && seen.add(token)) ordered.add(token);
      }
    }
    return ordered;
  }

  Set<String> _ignoredLoreIds = <String>{};

  void _toggleLoreProbabilityIgnore(String loreId) {
    final Set<String> next = Set<String>.of(_session.temporaryIgnoreLoreProbabilityIds);
    if (next.contains(loreId)) {
      next.remove(loreId);
    } else {
      next.add(loreId);
    }
    _session.setTemporaryIgnoreLoreProbabilityIds(next);
    setState(() => _ignoredLoreIds = next);
    _recompute();
  }

  String? _rawPresetContent(AppRuntime runtime, CompiledPromptItem row) {
    if (row.kind != 'preset') return null;
    final Preset? preset = runtime.presets.defaultFor(
      widget.storyId,
      activePresetId: _session.story.settings.activePresetId,
    );
    if (preset == null) return null;
    for (final PresetBlock b in preset.blocks) {
      if (b.identifier == row.identifier) return b.content;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final AppRuntime runtime = ref.watch(runtimeProvider);
    ref.watch(dataRevisionProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final PromptPreviewBundle? bundle = _bundle;

    return Material(
      color: scheme.surface,
      child: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(s['promptPanel.title'], style: theme.textTheme.titleMedium),
                ),
                IconButton(
                  tooltip: s['promptPanel.previewBody'],
                  constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                  icon: const Icon(Icons.code),
                  onPressed: bundle == null ? null : () => _openWireBody(bundle, s),
                ),
                IconButton(
                  tooltip: s['promptPanel.refresh'],
                  constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                  icon: const Icon(Icons.refresh),
                  onPressed: _recompute,
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: TextField(
              key: const Key('promptPanelDraftField'),
              controller: _draftController,
              minLines: 1,
              maxLines: 3,
              onChanged: (_) => _recompute(),
              decoration: InputDecoration(
                isDense: true,
                labelText: s['promptPanel.draftLabel'],
                hintText: s['promptPanel.draftHint'],
              ),
            ),
          ),
          Expanded(
            child: bundle == null
                ? _buildErrorState(theme, s)
                : _buildBody(theme, s, runtime, story, bundle),
          ),
        ],
      ),
    );
  }

  Widget _buildErrorState(ThemeData theme, AppStrings s) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        Icon(Icons.error_outline, size: 40, color: theme.colorScheme.error),
        const SizedBox(height: 12),
        Text(redact(_errorMessage ?? ''), style: theme.textTheme.bodyMedium),
        const SizedBox(height: 16),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            FilledButton.tonalIcon(
              style: FilledButton.styleFrom(minimumSize: const Size(44, 44)),
              onPressed: () => unawaited(_openStorySettings()),
              icon: const Icon(Icons.tune, size: 18),
              label: Text(s['promptPanel.openBudgetSettings']),
            ),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(minimumSize: const Size(44, 44)),
              onPressed: _recompute,
              icon: const Icon(Icons.refresh, size: 18),
              label: Text(s['common.retry']),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildBody(
    ThemeData theme,
    AppStrings s,
    AppRuntime runtime,
    Story? story,
    PromptPreviewBundle bundle,
  ) {
    final ColorScheme scheme = theme.colorScheme;
    final StorySettings settings = story?.settings ?? _session.story.settings;
    final CompiledPrompt prompt = bundle.prompt;
    final List<CompiledPromptItem> rows = _rows(prompt);
    final List<String> unknownMacros = _unknownMacros(prompt);
    final Preset? preset = runtime.presets.defaultFor(
      widget.storyId,
      activePresetId: settings.activePresetId,
    );
    final int effectiveWindow = SamplingPlan.resolveContextBudget(
      settings,
      providerContextWindow: bundle.provider.contextWindow,
    );
    final int inputBudget = (effectiveWindow - prompt.trace.reservedOutputTokens).clamp(0, 1 << 30);

    final List<String> notices = <String>[
      for (final String marker in prompt.missingMarkers)
        s.t('promptPanel.missingMarker', <String, Object?>{'marker': marker}),
      if (prompt.prefillMapped && prompt.prefillText.isNotEmpty)
        s['promptPanel.prefillCompatMapped'],
      if (settings.promptMode == PromptMode.tavernCompat) s['promptPanel.tavernNotesHint'],
    ];
    final List<String> ignoredLabels = <String>[
      for (final SamplingField f in bundle.sampling.ignored) _samplingFieldName(s, f),
    ];

    return CustomScrollView(
      slivers: <Widget>[
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Card(
                  margin: EdgeInsets.zero,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: <Widget>[
                            ChoiceChip(
                              label: Text(s['settings.promptMode.tavernCompat']),
                              selected: settings.promptMode == PromptMode.tavernCompat,
                              onSelected: (_) => _setPromptMode(PromptMode.tavernCompat),
                            ),
                            ChoiceChip(
                              label: Text(s['settings.promptMode.asterEnhanced']),
                              selected: settings.promptMode == PromptMode.asterEnhanced,
                              onSelected: (_) => _setPromptMode(PromptMode.asterEnhanced),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        _kv(s['promptPanel.presetLabel'],
                            preset?.name ?? s['promptPanel.noPreset']),
                        _kv(s['promptPanel.providerModel'],
                            '${bundle.provider.name} · ${bundle.generation.model}'),
                        _kv(
                          s['promptPanel.tokenSummary'],
                          s.t('promptPanel.tokenSummaryValue', <String, Object?>{
                            'input': '${prompt.trace.totalInputTokens}',
                            'reserved': '${prompt.trace.reservedOutputTokens}',
                            'window': '$effectiveWindow',
                            'providerWindow': '${bundle.provider.contextWindow}',
                            'budget': '$inputBudget',
                          }),
                        ),
                        _kv(
                          s['promptPanel.samplingSummary'],
                          'temperature=${bundle.sampling.temperature.toStringAsFixed(2)}, '
                          'top_p=${bundle.sampling.topP.toStringAsFixed(2)}, '
                          'max_tokens=${bundle.sampling.maxTokens}, '
                          'min_p=${settings.minP}, '
                          'freq_pen=${settings.frequencyPenalty}, '
                          'pres_pen=${settings.presencePenalty}',
                        ),
                        if (ignoredLabels.isNotEmpty)
                          _kv(
                            s['promptPanel.ignoredSampling'],
                            ignoredLabels.join(' / '),
                          ),
                        if (prompt.trace.loreTargetBudget > 0 || prompt.trace.loreUsedTokens > 0)
                          _kv(
                            s['promptPanel.loreBudgetLabel'],
                            s.t('promptPanel.loreBudgetValue', <String, Object?>{
                              'target': '${prompt.trace.loreTargetBudget}',
                              'used': '${prompt.trace.loreUsedTokens}',
                              'protected': '${prompt.trace.loreProtectedTokens}',
                            }),
                          ),
                        if (prompt.macroSnapshot != null)
                          _kv(
                            s['promptPanel.macroSeedLabel'],
                            '${prompt.macroSnapshot!.seed}',
                          ),
                        const SizedBox(height: 6),
                        Text(s['promptPanel.extraBodyLabel'], style: theme.textTheme.labelMedium),
                        const SizedBox(height: 4),
                        SelectableText(
                          const JsonEncoder.withIndent('  ').convert(settings.extraBody),
                          style: theme.textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: <Widget>[
                            FilledButton.tonalIcon(
                              style: FilledButton.styleFrom(
                                minimumSize: const Size(44, 44),
                              ),
                              onPressed: () => _openWireBody(bundle, s),
                              icon: const Icon(Icons.data_object, size: 18),
                              label: Text(s['promptPanel.previewBody']),
                            ),
                            OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                minimumSize: const Size(44, 44),
                              ),
                              onPressed: () => unawaited(_openStorySettings()),
                              icon: const Icon(Icons.tune, size: 18),
                              label: Text(s['promptPanel.budgetSettings']),
                            ),
                            OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                minimumSize: const Size(44, 44),
                              ),
                              onPressed: () {
                                _session.rerollMacroSeed();
                                _recompute();
                              },
                              icon: const Icon(Icons.casino_outlined, size: 18),
                              label: Text(s['promptPanel.rerollMacroSeed']),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                if (notices.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 8),
                  for (final String notice in notices)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        decoration: BoxDecoration(
                          color: scheme.tertiaryContainer.withValues(alpha: 0.55),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Icon(Icons.warning_amber_rounded,
                                size: 18, color: scheme.onTertiaryContainer),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                notice,
                                style: TextStyle(
                                  color: scheme.onTertiaryContainer,
                                  fontSize: 12.5,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
                if (unknownMacros.isNotEmpty)
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(top: 4),
                    padding: const EdgeInsets.all(10),
                    color: scheme.tertiaryContainer.withValues(alpha: 0.4),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          s.t('promptPanel.unknownMacros', <String, Object?>{
                            'macros': unknownMacros.join('、'),
                          }),
                          style: TextStyle(color: scheme.onTertiaryContainer),
                        ),
                        Wrap(
                          spacing: 6,
                          children: <Widget>[
                            for (final String macro in unknownMacros)
                              ActionChip(
                                tooltip: macro,
                                label: Text('${s['promptPanel.ignoreMacro']}: $macro'),
                                onPressed: () => setState(() {
                                  _ignoredMacros.add(macro);
                                }),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                if (prompt.trace.warnings.isNotEmpty)
                  ExpansionTile(
                    tilePadding: const EdgeInsets.symmetric(horizontal: 4),
                    title: Text(
                      s.t('promptPanel.traceWarnings', <String, Object?>{
                        'n': '${prompt.trace.warnings.length}',
                      }),
                      style: theme.textTheme.labelMedium,
                    ),
                    children: <Widget>[
                      for (final String w in prompt.trace.warnings)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Text(w, style: theme.textTheme.bodySmall),
                          ),
                        ),
                    ],
                  ),
                if (_tempDisabled.isNotEmpty)
                  Container(
                    margin: const EdgeInsets.symmetric(vertical: 6),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: scheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            s.t('promptPanel.tempDisabledCount', <String, Object?>{
                              'n': '${_tempDisabled.length}',
                            }),
                            style: TextStyle(color: scheme.onSecondaryContainer),
                          ),
                        ),
                        TextButton(
                          style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
                          onPressed: _restoreAllTempDisabled,
                          child: Text(s['promptPanel.restoreAllDisabled']),
                        ),
                      ],
                    ),
                  )
                else
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 6, 4, 2),
                    child: Text(
                      s['promptPanel.tempDisableHint'],
                      style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ),
              ],
            ),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
          sliver: SliverList.builder(
            itemCount: rows.length,
            itemBuilder: (BuildContext context, int index) =>
                _buildRow(context, s, runtime, rows[index], index, bundle),
          ),
        ),
      ],
    );
  }

  Widget _buildRow(
    BuildContext context,
    AppStrings s,
    AppRuntime runtime,
    CompiledPromptItem row,
    int index,
    PromptPreviewBundle bundle,
  ) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final bool isSent = row.decision == BlockDecision.kept || row.decision == BlockDecision.trimmed;
    final bool canTempDisable = row.kind == 'preset' && row.identifier.isNotEmpty;
    final String statusLabel = _statusLabel(s, row);
    final Color statusColor = _statusColor(scheme, row, isSent);
    final String rowKey = 'promptRow-${row.identifier}-$index';
    final bool expanded = _expandedIds.contains(rowKey);
    final String? rawPreset = _rawPresetContent(runtime, row);
    final bool showRawSwitch =
        expanded && rawPreset != null && rawPreset.trim().isNotEmpty && rawPreset != row.text;
    final bool showRaw = expanded && showRawSwitch && _rawSelected.contains(rowKey);
    final bool hasRegexBefore = expanded && row.beforeText != null && row.beforeText != row.text;
    final bool showRegexBefore = hasRegexBefore && _regexBeforeSelected.contains(rowKey);
    final String displayText = showRegexBefore ? row.beforeText! : (showRaw ? rawPreset : row.text);
    final bool loreProbabilityMissed = row.reason == 'probability_miss';
    final bool loreProbabilityIgnored = row.loreEntryId != null &&
        (_ignoredLoreIds.contains(row.loreEntryId) ||
            _session.temporaryIgnoreLoreProbabilityIds.contains(row.loreEntryId));

    return Card(
      margin: const EdgeInsets.only(bottom: 6),
      color: isSent ? null : scheme.surfaceContainerHighest.withValues(alpha: 0.55),
      child: Column(
        children: <Widget>[
          InkWell(
            onTap: () => setState(() {
              if (expanded) {
                _expandedIds.remove(rowKey);
              } else {
                _expandedIds.add(rowKey);
              }
            }),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 52),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    SizedBox(
                      width: 28,
                      child: Text('${index + 1}', style: theme.textTheme.labelSmall),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: <Widget>[
                              _RoleChip(role: row.role),
                              Text(row.label, style: theme.textTheme.titleSmall),
                              if (row.depth != null)
                                Text('atDepth=${row.depth}', style: theme.textTheme.labelSmall),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '${row.source} · ${row.tokens}t'
                            '${row.injectionOrder != null && row.injectionOrder != 0 ? ' · order=${row.injectionOrder}' : ''}',
                            style: theme.textTheme.labelSmall
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                          const SizedBox(height: 4),
                          Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            children: <Widget>[
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  border: Border.all(color: statusColor.withValues(alpha: 0.7)),
                                  borderRadius: BorderRadius.circular(5),
                                ),
                                child: Text(
                                  statusLabel,
                                  style: theme.textTheme.labelSmall?.copyWith(color: statusColor),
                                ),
                              ),
                              if (row.regexRuleCount > 0)
                                Text(
                                  s.t('promptPanel.regexAppliedBadge', <String, Object?>{
                                    'rules': '${row.regexRuleCount}',
                                    'hits': '${row.regexHitCount}',
                                  }),
                                  style:
                                      theme.textTheme.labelSmall?.copyWith(color: scheme.primary),
                                ),
                            ],
                          ),
                          if (row.reasonDetail != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 3),
                              child: Text(
                                row.reasonDetail!,
                                style: theme.textTheme.labelSmall
                                    ?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                            ),
                          if (loreProbabilityMissed || loreProbabilityIgnored)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: TextButton.icon(
                                  style: TextButton.styleFrom(minimumSize: const Size(44, 36)),
                                  onPressed: row.loreEntryId == null
                                      ? null
                                      : () => _toggleLoreProbabilityIgnore(row.loreEntryId!),
                                  icon: Icon(
                                      loreProbabilityIgnored
                                          ? Icons.refresh_outlined
                                          : Icons.casino_outlined,
                                      size: 15),
                                  label: Text(loreProbabilityIgnored
                                      ? s['promptPanel.restoreLoreProbability']
                                      : s['promptPanel.ignoreLoreProbability']),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (canTempDisable)
                      Switch(
                        key: Key('promptDisableSwitch-${row.identifier}'),
                        value: _tempDisabled.contains(row.identifier),
                        onChanged: (bool disable) => _toggleTempDisable(row.identifier, disable),
                      )
                    else
                      Icon(
                        expanded ? Icons.expand_less : Icons.expand_more,
                        size: 20,
                        color: scheme.onSurfaceVariant,
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (expanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    children: <Widget>[
                      Text(
                        row.name != null && row.name!.isNotEmpty
                            ? 'name: ${row.name}'
                            : s['promptPanel.fullTextLabel'],
                        style: theme.textTheme.labelSmall,
                      ),
                      if (hasRegexBefore)
                        TextButton(
                          style: TextButton.styleFrom(minimumSize: const Size(44, 40)),
                          onPressed: () => setState(() {
                            if (_regexBeforeSelected.contains(rowKey)) {
                              _regexBeforeSelected.remove(rowKey);
                            } else {
                              _regexBeforeSelected.add(rowKey);
                            }
                          }),
                          child: Text(showRegexBefore
                              ? s['promptPanel.regexAfter']
                              : s['promptPanel.regexBefore']),
                        ),
                      if (showRawSwitch)
                        TextButton(
                          style: TextButton.styleFrom(minimumSize: const Size(44, 40)),
                          onPressed: () => setState(() {
                            if (_rawSelected.contains(rowKey)) {
                              _rawSelected.remove(rowKey);
                            } else {
                              _rawSelected.add(rowKey);
                            }
                          }),
                          child: Text(
                              showRaw ? s['promptPanel.afterMacro'] : s['promptPanel.beforeMacro']),
                        ),
                    ],
                  ),
                  const Divider(height: 8),
                  SelectableText.rich(
                    _highlightMacros(displayText.isEmpty ? '—' : displayText),
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  final Set<String> _rawSelected = <String>{};
  final Set<String> _regexBeforeSelected = <String>{};

  TextSpan _highlightMacros(String text) {
    final List<InlineSpan> children = <InlineSpan>[];
    final RegExp re = RegExp(r'\{\{[^{}]+\}\}');
    int last = 0;
    for (final RegExpMatch m in re.allMatches(text)) {
      if (m.start > last) children.add(TextSpan(text: text.substring(last, m.start)));
      children.add(TextSpan(
        text: m.group(0),
        style: const TextStyle(backgroundColor: Color(0x554CAF50)),
      ));
      last = m.end;
    }
    if (last < text.length) children.add(TextSpan(text: text.substring(last)));
    return TextSpan(style: const TextStyle(fontFamily: 'monospace'), children: children);
  }

  String _statusLabel(AppStrings s, CompiledPromptItem row) {
    if (row.temporarilyDisabled || row.reason == 'temporarily_disabled') {
      return s['promptPanel.status.tempDisabled'];
    }
    switch (row.decision) {
      case BlockDecision.kept:
      case BlockDecision.overflow:
        return row.protectedBlock
            ? s['promptPanel.status.protected']
            : s['promptPanel.status.kept'];
      case BlockDecision.trimmed:
        return s['promptPanel.status.trimmed'];
      case BlockDecision.dropped:
        final String r = row.reason ?? 'budget';
        if (r == 'disabled') return s['promptPanel.status.disabled'];
        final String reasonText = _dropReasonLabel(s, r);
        if (r.startsWith('budget') || r.startsWith('category_cap')) {
          return s.t('promptPanel.status.droppedReason', <String, Object?>{
            'reason': reasonText,
          });
        }
        return reasonText;
    }
  }

  String _dropReasonLabel(AppStrings s, String reason) {
    if (reason.startsWith('category_cap:')) {
      final String cat = reason.substring('category_cap:'.length);
      return s.t('promptPanel.reason.categoryCap', <String, Object?>{'group': cat});
    }
    return switch (reason) {
      'budget' => s['promptPanel.reason.budget'],
      'probability_miss' => s['promptPanel.reason.probabilityMiss'],
      'secondary_logic_miss' => s['promptPanel.reason.secondaryLogicMiss'],
      'keyword_miss' => s['promptPanel.reason.keywordMiss'],
      'invalid_regex' => s['promptPanel.reason.invalidRegex'],
      'not_in_prompt_order' => s['promptPanel.reason.notInOrder'],
      'state_off' => s['promptPanel.reason.stateOff'],
      'empty' => s['promptPanel.reason.empty'],
      _ => reason,
    };
  }

  Color _statusColor(ColorScheme scheme, CompiledPromptItem row, bool isSent) {
    if (!isSent) return scheme.outline;
    if (row.protectedBlock) return scheme.primary;
    if (row.decision == BlockDecision.trimmed) return scheme.tertiary;
    return scheme.secondary;
  }

  String _samplingFieldName(AppStrings s, SamplingField field) => switch (field) {
        SamplingField.temperature => s['sampling.field.temperature'],
        SamplingField.topP => s['sampling.field.topP'],
        SamplingField.frequencyPenalty => s['sampling.field.frequencyPenalty'],
        SamplingField.presencePenalty => s['sampling.field.presencePenalty'],
        SamplingField.minP => s['sampling.field.minP'],
        SamplingField.stopSequences => s['sampling.field.stopSequences'],
        SamplingField.maxOutputTokens => s['sampling.field.maxOutputTokens'],
      };

  Widget _kv(String key, String value) => Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Text('$key：$value', style: const TextStyle(fontSize: 12.5)),
      );

  Future<void> _openStorySettings() async {
    final GoRouter router = GoRouter.of(context);
    unawaited(Navigator.of(context).maybePop());
    await router.push<void>('/settings?story=${widget.storyId}');
  }

  Future<void> _openWireBody(PromptPreviewBundle bundle, AppStrings s) async {
    // Recompute with the current draft so the preview button always reflects
    // the latest text even if focus/change debounce has not fired.
    final Map<String, Object?> fresh = _session.previewRequestBody(
      _draftController.text,
      directorNote: widget.directorNote,
      disabledPresetBlockIds: _tempDisabled,
    );
    final String bodyJson = const JsonEncoder.withIndent('  ').convert(fresh);
    final Map<String, String> headers = redactedRequestHeaders(bundle.provider);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext sheetContext) => SafeArea(
        child: FractionallySizedBox(
          heightFactor: 0.92,
          child: Column(
            children: <Widget>[
              AppBar(
                automaticallyImplyLeading: false,
                title: Text(s['promptPanel.previewBodyTitle']),
                actions: <Widget>[
                  TextButton.icon(
                    style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: jsonEncode(fresh)));
                      if (sheetContext.mounted) {
                        ScaffoldMessenger.of(sheetContext).showSnackBar(
                          SnackBar(content: Text(s['promptPanel.copiedBody'])),
                        );
                      }
                    },
                    icon: const Icon(Icons.copy, size: 18),
                    label: Text(s['common.copy']),
                  ),
                  IconButton(
                    constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(sheetContext).pop(),
                  ),
                ],
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: <Widget>[
                    Text(s['promptPanel.redactedHeadersLabel']),
                    const SizedBox(height: 4),
                    SelectableText(
                      const JsonEncoder.withIndent('  ').convert(headers),
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                    ),
                    const Divider(height: 24),
                    Text(s['promptPanel.httpBodyLabel']),
                    const SizedBox(height: 6),
                    SelectableText(
                      bodyJson,
                      key: const Key('promptWireBodyJsonText'),
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RoleChip extends StatelessWidget {
  const _RoleChip({required this.role});

  final String role;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Color bg = switch (role) {
      'user' => scheme.primaryContainer,
      'assistant' => scheme.secondaryContainer,
      _ => scheme.surfaceContainerHighest,
    };
    final Color fg = switch (role) {
      'user' => scheme.onPrimaryContainer,
      'assistant' => scheme.onSecondaryContainer,
      _ => scheme.onSurfaceVariant,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(4)),
      child: Text(role, style: TextStyle(color: fg, fontSize: 11, fontWeight: FontWeight.w600)),
    );
  }
}
