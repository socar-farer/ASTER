// Read-only per-turn diagnostics: token budget/cache, timing, memory recall
// reasons, lorebook decisions, patch ops, cast proposals and optional critic.
// Opens only on explicit user action; never regenerates or rewrites anything.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/context/context_compiler.dart';
import '../../core/domain/cast_proposal.dart';
import '../../core/domain/message.dart';
import '../../core/domain/state_patch.dart';
import '../../core/domain/story.dart';
import '../../core/domain/turn.dart';
import '../../core/domain/world.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/narrative_critic.dart';
import '../../core/services/story_session.dart';
import '../../l10n/strings.dart';

Future<void> showTurnDiagnosticsSheet(
  BuildContext context, {
  required String storyId,
  Turn? turn,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) => TurnDiagnosticsSheet(
      storyId: storyId,
      turn: turn,
    ),
  );
}

class TurnDiagnosticsSheet extends ConsumerStatefulWidget {
  const TurnDiagnosticsSheet({super.key, required this.storyId, this.turn});

  final String storyId;
  final Turn? turn;

  @override
  ConsumerState<TurnDiagnosticsSheet> createState() => _TurnDiagnosticsSheetState();
}

class _TurnDiagnosticsSheetState extends ConsumerState<TurnDiagnosticsSheet> {
  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final Story? story = runtime.stories.byId(widget.storyId);
    final Branch? branch = story == null
        ? null
        : (story.activeBranchId == null
            ? runtime.stories.mainBranch(story.id)
            : runtime.stories.branchById(story.activeBranchId!));
    final Turn? turn = widget.turn ??
        (branch == null ? null : runtime.turns.recent(branch.id, limit: 1).firstOrNull);
    if (turn == null) {
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(s['play.diagNone']),
        ),
      );
    }
    final GenerationTrace? trace = _decodeTrace(turn.traceJson);
    final Message? reply = turn.messageIds.isEmpty
        ? null
        : runtime.messages.byId(turn.messageIds.last);
    final Character? speaker = reply?.characterId == null
        ? null
        : runtime.worlds.characterById(reply!.characterId!);
    final List<CastProposal> proposals = runtime.castProposals.forTurn(turn.id);
    final List<PatchIssue> storedIssues = _mergeIssues(
      _storedPatchIssues(runtime, turn.id),
      _tracePatchIssues(turn.traceJson),
    );
    final Map<String, Object?>? fallbackInfo = _fallbackInfo(turn.traceJson);
    final Map<String, Object?> actionsInfo = _actionsInfo(turn.traceJson);
    final List<CriticIssue>? storedCritic = _storedCritic(turn.traceJson);
    final StorySession? session = story == null ? null : (StorySession(runtime, story: story)..load());
    // Strictly read-only: use the issues stored at commit time, or recompute
    // the zero-cost deterministic checks locally for older traces. Never call
    // a model from the diagnostics sheet.
    final List<CriticIssue> criticIssues = storedCritic ??
        (session == null
            ? const <CriticIssue>[]
            : runtime.critic.deterministicIssues(
                session: session,
                prose: reply?.content ?? '',
                speaker: speaker,
                messageId: reply?.id,
                patchValidation: storedIssues.isEmpty ? null : PatchValidation(storedIssues),
              ));

    final List<TraceEntry> memoryEntries = trace?.entries
            .where((TraceEntry e) =>
                e.candidateKind == 'memory' ||
                e.source.startsWith('mem.') ||
                e.source == 'memory')
            .toList(growable: false) ??
        const <TraceEntry>[];
    final List<TraceEntry> loreEntries = trace?.entries
            .where((TraceEntry e) => e.section == ContextSection.lorebook)
            .toList(growable: false) ??
        const <TraceEntry>[];
    final List<TraceEntry> trimmedEntries = trace?.entries
            .where((TraceEntry e) => e.decision != BlockDecision.kept)
            .toList(growable: false) ??
        const <TraceEntry>[];
    final String model = story?.settings.modelId ?? '—';

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.8,
      maxChildSize: 0.95,
      builder: (BuildContext context, ScrollController scroll) => ListView(
        controller: scroll,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
        children: <Widget>[
          Text(s['play.diagnosticsTitle'], style: theme.textTheme.titleLarge),
          const SizedBox(height: 8),
          if (trace != null) ...<Widget>[
            _sectionTitle(context, s['play.diagContext']),
            Text(
              s.t('play.diagBudget', <String, Object?>{
                'used': trace.usedTokens,
                'budget': trace.budgetTokens - trace.reservedOutputTokens,
                'cacheable': trace.cacheableTokens,
                'hash': trace.prefixHash.isEmpty ? '—' : trace.prefixHash,
              }),
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 6),
            Text(
              s.t('play.diagTiming', <String, Object?>{
                'ttft': turn.ttftMs,
                'total': turn.totalMs,
                'model': model,
              }),
              style: theme.textTheme.bodySmall,
            ),
            Text(
              s.t('play.diagUsage', <String, Object?>{
                'prompt': turn.promptTokens,
                'completion': turn.completionTokens,
                'estimated': turn.estimated ? s['play.diagEstimated'] : s['play.diagActual'],
              }),
              style: theme.textTheme.bodySmall,
            ),
            if (fallbackInfo != null)
              Text(
                s.t('play.diagFallback', <String, Object?>{
                  'provider': (fallbackInfo['providerName'] ?? fallbackInfo['providerId'] ?? '—').toString(),
                  'model': (fallbackInfo['model'] ?? '—').toString(),
                  'reason': (fallbackInfo['reason'] ?? '—').toString(),
                }),
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.tertiary),
              ),
            if (trace.warnings.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  trace.warnings.join('\n'),
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
                ),
              ),
          ],
          const SizedBox(height: 12),
          _sectionTitle(context, s['play.diagMemory']),
          if (memoryEntries.isEmpty)
            Text(s['play.diagNone'], style: theme.textTheme.bodySmall)
          else
            for (final TraceEntry e in memoryEntries.take(20))
              _row(
                context,
                title: '${e.source}  [${e.decision.name}]',
                subtitle: <String>[
                  if (e.score != null) 'score ${e.score!.toStringAsFixed(2)}',
                  if (e.reason != null) e.reason!,
                  if (e.note != null) e.note!,
                  if (e.tokens > 0) '${e.tokens}t',
                ].join(' · '),
              ),
          const SizedBox(height: 12),
          _sectionTitle(context, s['play.diagLore']),
          if (loreEntries.isEmpty)
            Text(s['play.diagNone'], style: theme.textTheme.bodySmall)
          else
            for (final TraceEntry e in loreEntries.take(20))
              _row(
                context,
                title: '${e.source}  [${e.decision.name}]',
                subtitle: <String>[
                  if (e.reason != null) e.reason!,
                  if (e.tokens > 0) '${e.tokens}t',
                ].join(' · '),
              ),
          if (trimmedEntries.isNotEmpty) ...<Widget>[
            const SizedBox(height: 12),
            _sectionTitle(context, s['play.diagTrim']),
            for (final TraceEntry e in trimmedEntries.take(15))
              _row(
                context,
                title: '${e.source}  [${e.decision.name}]',
                subtitle: <String>[
                  if (e.reason != null) e.reason!,
                  if (e.note != null) e.note!,
                  if (e.originalTokens != null) '${e.originalTokens}t → ${e.tokens}t',
                ].join(' · '),
              ),
          ],
          const SizedBox(height: 12),
          _sectionTitle(context, s['play.diagPatch']),
          if (turn.patch.ops.isEmpty)
            Text(s['play.diagNone'], style: theme.textTheme.bodySmall)
          else
            for (final op in turn.patch.ops)
              _row(
                context,
                title: '${op.kind.name} ${op.path}',
                subtitle: <String>[
                  if (op.value != null) '= ${op.value}',
                  if (op.reason.isNotEmpty) op.reason,
                  if (op.evidence.isNotEmpty) '“${op.evidence}”',
                ].join(' · '),
              ),
          if (storedIssues.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            _sectionTitle(context, s['play.diagValidation']),
            for (final PatchIssue issue in storedIssues)
              _row(
                context,
                title: '${issue.severity.name} · ${issue.code}',
                subtitle: <String>[
                  issue.message,
                  if (issue.path != null) issue.path!,
                ].join(' · '),
                color: issue.isError ? scheme.error : null,
              ),
          ],
          if (actionsInfo.isNotEmpty) ...<Widget>[
            const SizedBox(height: 12),
            _sectionTitle(context, s['play.diagActions']),
            for (final MapEntry<String, Object?> entry in actionsInfo.entries)
              _actionRow(context, entry.key, entry.value),
          ],
          const SizedBox(height: 12),
          _sectionTitle(context, s['play.diagCast']),
          if (proposals.isEmpty)
            Text(s['play.diagNone'], style: theme.textTheme.bodySmall)
          else
            for (final CastProposal p in proposals)
              _row(
                context,
                title: '${p.draft.name}  [${p.status.name}]',
                subtitle: <String>[
                  if (p.draft.role.isNotEmpty) p.draft.role,
                  if (p.draft.reason.isNotEmpty) p.draft.reason,
                  if (p.draft.evidence.isNotEmpty) '“${p.draft.evidence}”',
                ].join(' · '),
              ),
          const SizedBox(height: 12),
          _sectionTitle(context, s['play.diagCritic']),
          if (criticIssues.isEmpty)
            Text(s['play.diagNone'], style: theme.textTheme.bodySmall)
          else
            for (final CriticIssue issue in criticIssues)
              _row(
                context,
                title: '${issue.severity} · ${issue.code}'
                    '${issue.source == 'llm' ? ' · ${s['play.diagCriticLlm']}' : ''}',
                subtitle: <String>[
                  issue.message,
                  if (issue.evidence.isNotEmpty) '“${issue.evidence}”',
                  if (issue.suggestion.isNotEmpty) issue.suggestion,
                ].join(' · '),
                color: issue.isError ? scheme.error : null,
              ),
        ],
      ),
    );
  }

  Widget _actionRow(BuildContext context, String key, Object? raw) {
    final Map<String, Object?> data = raw is Map
        ? raw.map((Object? k, Object? v) => MapEntry(k.toString(), v))
        : <String, Object?>{};
    final String name = (data['name'] ?? key).toString();
    final bool ok = data['ok'] == true;
    final String reason = (data['reason'] ?? '').toString();
    final List<String> details = <String>[
      if (reason.isNotEmpty) reason,
      if (data['accepted'] is List && (data['accepted']! as List).isNotEmpty)
        'accepted: ${(data['accepted']! as List).join(', ')}',
      if (data['applied'] is List && (data['applied']! as List).isNotEmpty)
        'applied: ${(data['applied']! as List).join(', ')}',
      if (data['deferred'] is List && (data['deferred']! as List).isNotEmpty)
        'deferred: ${(data['deferred']! as List).join(', ')}',
    ];
    if (data['issues'] is List) {
      for (final Object? issue in data['issues']! as List) {
        if (issue is Map) {
          details.add('${issue['severity'] ?? ''}:${issue['code'] ?? ''} ${issue['message'] ?? ''}'.trim());
        }
      }
    }
    if (data['rejected'] is List) {
      for (final Object? rej in data['rejected']! as List) {
        if (rej is Map) {
          details.add('${rej['code'] ?? ''}: ${rej['message'] ?? ''}'.trim());
        }
      }
    }
    final AppStrings s = ref.read(stringsProvider);
    return _row(
      context,
      title: '$key · $name  [${ok ? s['play.diagOk'] : s['play.diagNotApplied']}]',
      subtitle: details.join(' · '),
      color: ok ? null : Theme.of(context).colorScheme.error,
    );
  }

  /// Stored critic issues (deterministic + optional utility review) from the
  /// turn trace. Returns null when the trace predates critic storage.
  List<CriticIssue>? _storedCritic(String rawTraceJson) {
    if (rawTraceJson.trim().isEmpty) return null;
    try {
      final Object? decoded = jsonDecode(rawTraceJson);
      if (decoded is! Map) return null;
      final Object? critic = decoded['critic'];
      if (critic is! Map) return null;
      final Object? issues = critic['issues'];
      if (issues is! List) return null;
      final List<CriticIssue> out = <CriticIssue>[];
      for (final Object? raw in issues) {
        final CriticIssue? issue = CriticIssue.fromJson(raw, source: 'deterministic');
        if (issue != null) out.add(issue);
      }
      return out;
    } on FormatException {
      return null;
    }
  }

  Map<String, Object?> _actionsInfo(String rawTraceJson) {
    if (rawTraceJson.trim().isEmpty) return const <String, Object?>{};
    try {
      final Object? decoded = jsonDecode(rawTraceJson);
      if (decoded is! Map) return const <String, Object?>{};
      final Object? actions = decoded['actions'];
      if (actions is! Map) return const <String, Object?>{};
      return actions.map((Object? k, Object? v) => MapEntry(k.toString(), v));
    } on FormatException {
      return const <String, Object?>{};
    }
  }

  Map<String, Object?>? _fallbackInfo(String rawTraceJson) {
    if (rawTraceJson.trim().isEmpty) return null;
    try {
      final Object? decoded = jsonDecode(rawTraceJson);
      if (decoded is! Map) return null;
      final Object? fb = decoded['fallback'];
      if (fb is! Map) return null;
      return fb.map((Object? k, Object? v) => MapEntry(k.toString(), v));
    } on FormatException {
      return null;
    }
  }

  List<PatchIssue> _mergeIssues(List<PatchIssue> a, List<PatchIssue> b) {
    final List<PatchIssue> out = List<PatchIssue>.of(a);
    for (final PatchIssue issue in b) {
      final bool exists = out.any((PatchIssue e) =>
          e.code == issue.code &&
          e.message == issue.message &&
          e.path == issue.path &&
          e.severity == issue.severity);
      if (!exists) out.add(issue);
    }
    return out;
  }

  List<PatchIssue> _tracePatchIssues(String rawTraceJson) {
    if (rawTraceJson.trim().isEmpty) return const <PatchIssue>[];
    try {
      final Object? decoded = jsonDecode(rawTraceJson);
      if (decoded is! Map) return const <PatchIssue>[];
      final Object? validation = decoded['patchValidation'];
      if (validation is! Map) return const <PatchIssue>[];
      final Object? issues = validation['issues'];
      if (issues is! List) return const <PatchIssue>[];
      final List<PatchIssue> out = <PatchIssue>[];
      for (final Object? entry in issues) {
        if (entry is! Map) continue;
        out.add(PatchIssue(
          severity: entry['severity'] == 'error' ? PatchSeverity.error : PatchSeverity.warning,
          code: (entry['code'] ?? 'validation').toString(),
          message: (entry['message'] ?? '').toString(),
          path: entry['path']?.toString(),
          opIndex: entry['opIndex'] is num ? (entry['opIndex']! as num).toInt() : null,
        ));
      }
      return out;
    } on FormatException {
      return const <PatchIssue>[];
    }
  }

  List<PatchIssue> _storedPatchIssues(AppRuntime runtime, String turnId) {
    final List<PatchIssue> out = <PatchIssue>[];
    for (final Map<String, Object?> row in runtime.states.patchesForTurn(turnId)) {
      final Object? raw = row['validation'];
      if (raw is! String || raw.trim().isEmpty) continue;
      try {
        final Object? decoded = jsonDecode(raw);
        if (decoded is! Map) continue;
        final Object? issues = decoded['issues'];
        if (issues is! List) continue;
        for (final Object? entry in issues) {
          if (entry is! Map) continue;
          final String severity = (entry['severity'] ?? 'warning').toString();
          out.add(PatchIssue(
            severity: severity == 'error' ? PatchSeverity.error : PatchSeverity.warning,
            code: (entry['code'] ?? 'validation').toString(),
            message: (entry['message'] ?? '').toString(),
            path: entry['path']?.toString(),
          ));
        }
      } on FormatException {
        // Ignore malformed stored validation JSON; diagnostics stay read-only.
      }
    }
    return out;
  }

  GenerationTrace? _decodeTrace(String raw) {
    if (raw.trim().isEmpty) return null;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map) {
        return GenerationTrace.fromJson(
          decoded.map((Object? k, Object? v) => MapEntry(k.toString(), v)),
        );
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  Widget _sectionTitle(BuildContext context, String text) => Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Text(
          text,
          style: Theme.of(context).textTheme.titleSmall?.copyWith(
                color: Theme.of(context).colorScheme.primary,
              ),
        ),
      );

  Widget _row(BuildContext context, {required String title, required String subtitle, Color? color}) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(title, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: color)),
            if (subtitle.trim().isNotEmpty)
              Text(
                subtitle,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
              ),
          ],
        ),
      );
}

extension _FirstOrNull<E> on Iterable<E> {
  E? get firstOrNull {
    final Iterator<E> it = iterator;
    return it.moveNext() ? it.current : null;
  }
}
