import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import '../domain/memory.dart';
import '../domain/message.dart';
import '../domain/story.dart';
import '../domain/story_state.dart';
import '../domain/style.dart';
import '../domain/world.dart';
import 'cast_dossier.dart';
import 'character_state.dart';
import '../text/token_estimator.dart';
import 'lorebook.dart';
import 'macros.dart';
import 'state_view.dart';

export 'lorebook.dart';
export 'macros.dart';
export 'state_view.dart';

/// Which part of the prompt a block belongs to.
///
/// The numeric priority is the doc's "8 levels": lower number wins under budget
/// pressure. [playerInput] sits at 0 because the user's newest message must never
/// be trimmed — a reply to a truncated question is worse than a shorter context.
/// [ooc] sits at the bottom because a director note is charged up front (it must
/// not be evicted by ordinary context) while it is *rendered* last.
enum ContextSection {
  playerInput(0, 'user input'),
  guardrails(1, 'guardrails'),
  outputContract(2, 'output contract'),
  styleGuide(3, 'style guide'),
  worldFacts(4, 'world & cast'),
  stateSnapshot(5, 'story state'),
  narrative(6, 'threads & memory'),
  lorebook(7, 'lorebook'),
  transcript(8, 'transcript'),
  ooc(9, 'director note (OOC)');

  const ContextSection(this.priority, this.label);

  final int priority;
  final String label;

  /// Sections that produce `system` messages rather than `user`/`assistant`.
  bool get isSystem => this != ContextSection.transcript && this != ContextSection.playerInput;
}

/// Vertical order inside the single static prefix.
///
/// Deliberately a flat list of integers rather than "sections in this order":
/// lore entries carry a position of their own (`before_char`, `after_char`,
/// `before_authors_note`, `after_authors_note`) and must land *between* two
/// sections without changing which trace section they belong to.
abstract final class _Slot {
  static const int guardrails = 1;
  static const int outputContract = 2;
  static const int styleGuide = 3;
  static const int worldFacts = 4;
  static const int loreBeforeChar = 5;
  static const int stateSnapshot = 6;
  static const int loreAfterChar = 7;
  static const int narrative = 8;
  static const int loreBeforeNote = 9;
  static const int authorNote = 10;
  static const int loreAfterNote = 11;
}

/// One candidate piece of context, before budget decisions.
class ContextBlock {
  ContextBlock({
    required this.section,
    required this.text,
    this.source = '',
    this.messageId,
    this.seq,
    this.required = false,
    this.order = 0,
    this.slot = 0,
    this.atDepth,
    this.trimOnBudget = true,
    this.afterTranscript = false,
    this.budgetGroup,
    this.pluginId,
    this.traceNote,
    this.diagnosticOnly = false,
  });

  final ContextSection section;
  final String text;
  final String source;
  final String? messageId;
  final int? seq;

  /// Required blocks are never dropped; if the budget cannot hold them the trace
  /// reports an overflow instead of silently cutting safety text.
  final bool required;

  /// Ordering within a slot.
  final int order;

  /// Where the block lands inside the single static prefix.
  ///
  /// Sections alone cannot express this: lore entries have to be spliced
  /// *between* world facts and the author's note, while their trace section
  /// stays [ContextSection.lorebook]. Slot values come from `_Slot`.
  final int slot;

  /// When set, the block is not part of the prefix: it is sent as its own
  /// `system` message this many transcript messages back from the end.
  final int? atDepth;

  /// Whether a narrative block may be tail-trimmed under budget pressure.
  /// Short guidance notes (e.g. the outline-free guide) are all-or-nothing:
  /// cutting half a directive is worse than omitting it.
  final bool trimOnBudget;

  /// Volatile narrative summaries (scene/arc/immediate) render *after* the
  /// transcript so the stable prefix (guardrails/world/canon/state) stays
  /// byte-identical between turns and prompt caches keep hitting.
  final bool afterTranscript;

  /// Budget category ("memory", "lore", "plugin"). Each category gets its own
  /// share cap so one kind of block cannot evict every other kind.
  final String? budgetGroup;

  /// Plugin attribution for trace / diagnostics.
  final String? pluginId;

  /// Extra trace explanation copied into the trace entry.
  final String? traceNote;

  /// Diagnostic-only row: never rendered or budgeted, only recorded in the
  /// trace as a dropped candidate with [traceNote] as its reason.
  final bool diagnosticOnly;

  int tokens(TokenEstimator e) => e.estimate(text);
}

/// Why a block did or did not make it into the prompt.
enum BlockDecision { kept, trimmed, dropped, overflow }

class TraceEntry {
  const TraceEntry({
    required this.section,
    required this.source,
    required this.decision,
    required this.tokens,
    this.originalTokens,
    this.messageId,
    this.seq,
    this.note,
    this.id,
    this.score,
    this.reason,
    this.candidateKind,
    this.pluginId,
    this.originalSource,
  });

  final ContextSection section;
  final String source;
  final BlockDecision decision;
  final int tokens;
  final int? originalTokens;
  final String? messageId;
  final int? seq;
  final String? note;

  /// Memory id / lore id / plugin note id this row refers to (when any).
  final String? id;

  /// Relevance or recall score, for memory candidates.
  final double? score;

  /// Machine-readable skip reason: `below_relevance_threshold`, `over_limit`,
  /// `duplicate_content`, `probability_miss`, `keyword_miss`, `budget`,
  /// `category_cap`, `branch`, `stale` ...
  final String? reason;

  /// `memory` / `lore` / `plugin` / `plugin-candidate`.
  final String? candidateKind;

  final String? pluginId;

  /// Original owner tag before dedupe/normalisation (e.g. shared vs story).
  final String? originalSource;

  Map<String, Object?> toJson() => <String, Object?>{
        'section': section.name,
        'source': source,
        'decision': decision.name,
        'tokens': tokens,
        if (originalTokens != null) 'originalTokens': originalTokens,
        if (messageId != null) 'messageId': messageId,
        if (seq != null) 'seq': seq,
        if (note != null) 'note': note,
        if (id != null) 'id': id,
        if (score != null) 'score': score,
        if (reason != null) 'reason': reason,
        if (candidateKind != null) 'candidateKind': candidateKind,
        if (pluginId != null) 'pluginId': pluginId,
        if (originalSource != null) 'originalSource': originalSource,
      };

  static TraceEntry fromJson(Map<String, Object?> j) {
    final String sectionName = (j['section'] ?? '').toString();
    final String decisionName = (j['decision'] ?? '').toString();
    return TraceEntry(
      section: ContextSection.values.firstWhere(
        (ContextSection s) => s.name == sectionName,
        orElse: () => ContextSection.narrative,
      ),
      source: (j['source'] ?? '').toString(),
      decision: BlockDecision.values.firstWhere(
        (BlockDecision d) => d.name == decisionName,
        orElse: () => BlockDecision.dropped,
      ),
      tokens: (j['tokens'] as num?)?.toInt() ?? 0,
      originalTokens: (j['originalTokens'] as num?)?.toInt(),
      messageId: j['messageId']?.toString(),
      seq: (j['seq'] as num?)?.toInt(),
      note: j['note']?.toString(),
      id: j['id']?.toString(),
      score: (j['score'] as num?)?.toDouble(),
      reason: j['reason']?.toString(),
      candidateKind: j['candidateKind']?.toString(),
      pluginId: j['pluginId']?.toString(),
      originalSource: j['originalSource']?.toString(),
    );
  }
}

/// Destination category a trace entry belongs to (shown in the "why sent"
/// panel next to the section, without changing the section enum).
String? traceDestination(TraceEntry e) {
  if (e.candidateKind == 'plugin' || e.pluginId != null) return 'plugin';
  if (e.section == ContextSection.lorebook) return 'lore';
  if (e.source.startsWith('mem.') || e.candidateKind == 'memory') return 'memory';
  if (e.section == ContextSection.transcript) return 'transcript';
  if (e.section == ContextSection.playerInput || e.section == ContextSection.ooc) return 'user';
  return 'system';
}

/// Rendered message in the final request.
///
/// [name] is the speaker's display name for `user`/`assistant` messages: chat
/// APIs accept it as an extra speaker hint. It is null for `system` messages and
/// for narration (the narrator has no in-world name).
class PromptMessage {
  const PromptMessage(this.role, this.content, {this.name});

  final String role;
  final String content;
  final String? name;

  Map<String, Object?> toJson() => <String, Object?>{
        'role': role,
        'content': content,
        if (name != null && name!.isNotEmpty) 'name': name,
      };
}

/// The audit trail the doc requires: every send can be explained token by token.
class GenerationTrace {
  GenerationTrace({
    required this.budgetTokens,
    required this.reservedOutputTokens,
    required this.entries,
    this.warnings = const <String>[],
    this.prefixHash = '',
    this.cacheableTokens = 0,
    this.volatileTokens = 0,
  });

  final int budgetTokens;
  final int reservedOutputTokens;
  final List<TraceEntry> entries;
  final List<String> warnings;

  /// SHA-256 of the static system prefix. Equal hashes across turns mean the
  /// provider's automatic prompt cache can hit; changing it invalidates it.
  final String prefixHash;

  /// Estimated tokens in the static prefix (cacheable) and everything else
  /// (volatile: transcript, tail summaries, player line, director note).
  final int cacheableTokens;
  final int volatileTokens;

  int tokensFor(BlockDecision d) =>
      entries.where((TraceEntry e) => e.decision == d).fold(0, (int a, TraceEntry e) => a + e.tokens);

  int get usedTokens => tokensFor(BlockDecision.kept);

  int get totalInputTokens => tokensFor(BlockDecision.kept);

  int count(BlockDecision d) => entries.where((TraceEntry e) => e.decision == d).length;

  Map<String, Object?> toJson() => <String, Object?>{
        'budgetTokens': budgetTokens,
        'reservedOutputTokens': reservedOutputTokens,
        'usedTokens': usedTokens,
        if (prefixHash.isNotEmpty) 'prefixHash': prefixHash,
        'cacheableTokens': cacheableTokens,
        'volatileTokens': volatileTokens,
        'entries': entries.map((TraceEntry e) => e.toJson()).toList(),
        'warnings': warnings,
      };

  /// Inverse of [toJson]. Unknown section/decision names degrade gracefully so
  /// a trace written by a newer build never breaks an older reader.
  static GenerationTrace fromJson(Map<String, Object?> j) {
    final Object? rawEntries = j['entries'];
    final List<TraceEntry> parsed = <TraceEntry>[];
    if (rawEntries is List) {
      for (final Object? raw in rawEntries) {
        if (raw is Map) {
          parsed.add(TraceEntry.fromJson(
            raw.map((Object? k, Object? v) => MapEntry(k.toString(), v)),
          ));
        }
      }
    }
    return GenerationTrace(
      budgetTokens: (j['budgetTokens'] as num?)?.toInt() ?? 0,
      reservedOutputTokens: (j['reservedOutputTokens'] as num?)?.toInt() ?? 0,
      entries: parsed,
      warnings: <String>[
        for (final Object? w in (j['warnings'] is List ? j['warnings']! as List : const <Object?>[]))
          w.toString(),
      ],
      prefixHash: (j['prefixHash'] ?? '').toString(),
      cacheableTokens: (j['cacheableTokens'] as num?)?.toInt() ?? 0,
      volatileTokens: (j['volatileTokens'] as num?)?.toInt() ?? 0,
    );
  }

  /// Returns a copy with one extra warning (used by degradation retries).
  GenerationTrace withWarning(String warning) => GenerationTrace(
        budgetTokens: budgetTokens,
        reservedOutputTokens: reservedOutputTokens,
        entries: entries,
        warnings: warnings.contains(warning) ? warnings : <String>[...warnings, warning],
        prefixHash: prefixHash,
        cacheableTokens: cacheableTokens,
        volatileTokens: volatileTokens,
      );

  /// Human-readable summary for the "why was this sent?" panel.
  String summarize() {
    final StringBuffer b = StringBuffer();
    b.writeln('input $usedTokens / ${budgetTokens - reservedOutputTokens} tokens '
        '(budget $budgetTokens, reserved output $reservedOutputTokens)');
    for (final ContextSection s in ContextSection.values) {
      final List<TraceEntry> kept = entries
          .where((TraceEntry e) => e.section == s && e.decision == BlockDecision.kept)
          .toList(growable: false);
      final int dropped =
          entries.where((TraceEntry e) => e.section == s && e.decision != BlockDecision.kept).length;
      if (kept.isEmpty && dropped == 0) continue;
      final int t = kept.fold(0, (int a, TraceEntry e) => a + e.tokens);
      b.writeln('- ${s.label}: ${kept.length} kept (${t}t), $dropped trimmed/dropped');
    }
    for (final String w in warnings) {
      b.writeln('! $w');
    }
    return b.toString().trimRight();
  }
}

/// A structured system note contributed by a plugin (or a feature with plugin
/// semantics) so the trace can attribute dispatching decisions back to the
/// plugin and candidate that produced them.
class PromptNote {
  const PromptNote({
    required this.text,
    this.source = '',
    this.pluginId,
    this.pluginName,
    this.candidateId,
    this.originalSource,
    this.order = 0,
  });

  final String text;

  /// Logical group inside the plugin, e.g. `memory` / `lore` / `preset`.
  final String source;
  final String? pluginId;
  final String? pluginName;
  final String? candidateId;
  final String? originalSource;
  final int order;
}

/// A memory recall candidate as passed to the compiler for trace diagnostics.
class MemoryTraceCandidate {
  const MemoryTraceCandidate({
    required this.id,
    required this.layer,
    required this.reason,
    required this.selected,
    this.score = 0,
    this.contentPreview = '',
    this.shared = false,
  });

  final String id;
  final MemoryLayer layer;
  final String reason;
  final bool selected;
  final double score;
  final String contentPreview;
  final bool shared;
}

/// Everything the compiler needs; all data is fetched by the caller so this stays
/// a pure function of its inputs (and therefore unit-testable without a DB).
class CompileRequest {
  const CompileRequest({
    required this.story,
    required this.world,
    required this.characters,
    required this.persona,
    required this.state,
    required this.transcript,
    required this.playerInput,
    this.lore = const <LoreEntry>[],
    this.memories = const <MemoryRecord>[],
    this.sharedMemories = const <MemoryRecord>[],
    this.threadsDigest = '',
    this.outlineDigest = '',
    this.storyReplyCount = 0,
    this.style,
    this.narrator,
    this.nextSeq = 0,
    this.activeSpeaker,
    this.extraSystemNotes = const <String>[],
    this.directorNote,
    this.now,
    this.knowledge = const <KnowledgeEntry>[],
    this.awayCharacterIds = const <String>{},
    this.promptNotes = const <PromptNote>[],
    this.memoryDiagnostics = const <MemoryTraceCandidate>[],
  });

  final Story story;
  final World world;
  final List<Character> characters;
  final Persona? persona;
  final StoryState state;
  final List<Message> transcript;
  final String playerInput;
  final List<LoreEntry> lore;
  final List<MemoryRecord> memories;

  /// Character-scoped facts inherited by this story. They are rendered before
  /// the story's own memories (a stable identity is a stronger constraint than
  /// a summary of what just happened), and their trace source is
  /// `mem.shared.<layer>` so the preview can tell the two apart.
  final List<MemoryRecord> sharedMemories;
  final String threadsDigest;

  /// Compact story-outline steering block (nodes + completion contract).
  /// Empty when the story has no enabled outline.
  final String outlineDigest;

  /// Total assistant replies already committed in this branch. Used only by
  /// the outline-free guide to pick a story phase; 0 is a safe default.
  final int storyReplyCount;
  final StyleProfile? style;
  final Character? narrator;
  final int nextSeq;
  final Character? activeSpeaker;
  final List<String> extraSystemNotes;

  /// One-off out-of-character direction for this turn only ("make her lie").
  ///
  /// Rendered last, after the player input, as its own `system` message. It is
  /// never written to the transcript and never charged against the player's line
  /// — both are reserved before ordinary context competes for budget.
  final String? directorNote;

  /// Clock used only for the `{{time}}` / `{{date}}` macros in tail text.
  ///
  /// Deliberately not baked into the cacheable prefix: passing a fresh `now`
  /// every turn must not change the opening `system` message.
  final DateTime? now;

  /// Per-character knowledge / beliefs visible to the active speaker only.
  final List<KnowledgeEntry> knowledge;

  /// Characters currently off stage; their private memories/knowledge stay out
  /// of the prompt and their cast line is marked as absent.
  final Set<String> awayCharacterIds;

  /// Structured notes (plugins etc.) with attribution.
  final List<PromptNote> promptNotes;

  /// Full recall candidate list with accept/skip reasons, appended to trace.
  final List<MemoryTraceCandidate> memoryDiagnostics;

  StorySettings get settings => story.settings;
}

class CompiledPrompt {
  const CompiledPrompt({
    required this.messages,
    required this.trace,
    required this.stateRevision,
  });

  final List<PromptMessage> messages;
  final GenerationTrace trace;

  /// Revision the model was told about, so a patch built on a different revision
  /// can be rejected rather than applied to a state the model never saw.
  final int stateRevision;

  int get estimatedTokens =>
      messages.fold(0, (int a, PromptMessage m) => a + TokenEstimator().estimate(m.content));

  /// What the user sees in the pre-send preview.
  String preview() => messages
      .map((PromptMessage m) =>
          '──── ${m.role.toUpperCase()}${m.name == null || m.name!.isEmpty ? '' : ' (${m.name})'} ────\n'
          '${m.content}')
      .join('\n\n');
}

/// Builds the request payload under a token budget, and records every decision.
///
/// Shape of the output (this is what providers' prompt caches want):
///
/// 1. one opening `system` message holding every static block, in a fixed order
///    (`guardrails → outputContract → styleGuide → worldFacts → stateSnapshot →
///    narrative → lorebook`), with no time-dependent text in it;
/// 2. the transcript as real `user` / `assistant` turns, in order, with adjacent
///    same-speaker turns merged;
/// 3. the player's newest line as the final `user` message;
/// 4. an optional one-off director note as a trailing `system` message.
///
/// Strategy inside that shape: player input and the director note are reserved
/// first (they are never trimmed); then static blocks in priority order; then the
/// transcript from newest backwards, because the tail is what matters. The
/// transcript is the only section allowed to be partially included.
class ContextCompiler {
  const ContextCompiler({TokenEstimator estimator = const TokenEstimator()}) : _estimator = estimator;

  final TokenEstimator _estimator;


  CompiledPrompt compile(CompileRequest req) {
    final int budget = req.settings.maxContextTokens;
    final int reserved = req.settings.reservedOutputTokens;
    final int limit = math.max(200, budget - reserved);

    final List<TraceEntry> entries = <TraceEntry>[];
    final List<String> warnings = <String>[];

    // Static text gets identity macros; time/date stay unresolved here on
    // purpose so the cacheable prefix cannot drift between turns.
    final MacroContext prefixCtx = _macroContext(req, withTime: false);
    final MacroContext tailCtx = _macroContext(req, withTime: true);

    final String inputText = applyMacros(req.playerInput, tailCtx).trim();
    final String noteText = applyMacros(req.directorNote ?? '', tailCtx).trim();

    int used = 0;

    // 1. Player input is reserved up front: it is never trimmed or dropped.
    final int inputTokens = _estimator.estimate(inputText);
    used += inputTokens;
    entries.add(TraceEntry(
      section: ContextSection.playerInput,
      source: 'player',
      decision: BlockDecision.kept,
      tokens: inputTokens,
    ));
    if (inputTokens > limit * 0.6) {
      warnings.add('player input is very large (${inputTokens}t); reply quality may degrade');
    }

    // 2. The director note outranks ordinary context but may not evict the
    //    player's own line, so it is charged immediately after it.
    int noteTokens = 0;
    if (noteText.isNotEmpty) {
      noteTokens = _estimator.estimate(noteText);
      used += noteTokens;
      entries.add(TraceEntry(
        section: ContextSection.ooc,
        source: 'director',
        decision: BlockDecision.kept,
        tokens: noteTokens,
        note: 'one-off direction, kept out of the transcript',
      ));
      if (inputTokens + noteTokens > limit) {
        warnings.add(
            'player input and director note alone use ${inputTokens + noteTokens}t '
            'of the ${limit}t input budget');
      }
    }

    // 3. Static blocks, in priority order.
    //
    // Transcript protection: the transcript reserve is carved out *before*
    // optional blocks compete, so memory/lore/plugin blocks can never evict the
    // whole recent conversation. The reserve only applies when there is a
    // transcript to protect; an empty history should not idle budget.
    final bool hasTranscript = req.transcript.any((Message m) =>
        m.includeInPrompt && !m.deleted && m.content.trim().isNotEmpty);
    final int transcriptReserve = hasTranscript
        ? (limit * req.settings.effectiveTranscriptReserveRatio).round()
        : 0;
    final int optionalCeiling = math.max(used, limit - transcriptReserve);
    final Map<String, int> categoryCaps = <String, int>{
      if (req.settings.memoryBudgetRatio > 0)
        'memory': (limit * req.settings.memoryBudgetRatio).round(),
      if (req.settings.loreBudgetRatio > 0)
        'lore': (limit * req.settings.loreBudgetRatio).round(),
      if (req.settings.pluginBudgetRatio > 0)
        'plugin': (limit * req.settings.pluginBudgetRatio).round(),
    };
    final Map<String, int> categoryUsed = <String, int>{};

    final int stateLeafCount = groupState(req.state)
        .fold<int>(0, (int sum, StateGroup g) => sum + g.leaves.length);
    if (stateLeafCount > 60) {
      warnings.add('state snapshot truncated to 60/$stateLeafCount leaves (priority: scene, speaker, inventory)');
    }

    final List<ContextBlock> blocks = <ContextBlock>[
      ..._fixedBlocks(req, prefixCtx),
      ..._loreBlocks(req, prefixCtx, warnings),
      ..._memoryBlocks(req, prefixCtx),
    ]..sort(_compare);

    final Map<ContextSection, List<ContextBlock>> keptSections =
        <ContextSection, List<ContextBlock>>{};

    for (final ContextBlock b in blocks) {
      if (b.diagnosticOnly) {
        entries.add(TraceEntry(
          section: b.section,
          source: b.source,
          decision: BlockDecision.dropped,
          tokens: 0,
          originalTokens: 0,
          note: b.traceNote,
          reason: b.traceNote,
          candidateKind: b.budgetGroup,
          pluginId: b.pluginId,
        ));
        continue;
      }
      final int t = b.tokens(_estimator);
      final String? group = b.budgetGroup;
      final int? cap = group == null ? null : categoryCaps[group];
      final int groupUsed = group == null ? 0 : (categoryUsed[group] ?? 0);
      final int groupRoom = cap == null ? limit : cap - groupUsed;
      final int ceiling = b.required ? limit : optionalCeiling;
      if (!b.required && groupRoom <= 0) {
        entries.add(TraceEntry(
          section: b.section,
          source: b.source,
          decision: BlockDecision.dropped,
          tokens: 0,
          originalTokens: t,
          messageId: b.messageId,
          seq: b.seq,
          note: '$group budget cap reached',
          candidateKind: group,
          pluginId: b.pluginId,
        ));
        continue;
      }
      final int effectiveCeiling =
          b.required ? limit : math.min(ceiling, used + groupRoom);
      if (used + t <= effectiveCeiling) {
        used += t;
        if (group != null) categoryUsed[group] = groupUsed + t;
        (keptSections[b.section] ??= <ContextBlock>[]).add(b);
        entries.add(TraceEntry(
          section: b.section,
          source: b.source,
          decision: BlockDecision.kept,
          tokens: t,
          messageId: b.messageId,
          seq: b.seq,
          note: b.traceNote,
          candidateKind: group,
          pluginId: b.pluginId,
        ));
        continue;
      }
      if (b.required) {
        // Safety text is never cut; spend the budget and record the overflow.
        used += t;
        if (group != null) categoryUsed[group] = groupUsed + t;
        (keptSections[b.section] ??= <ContextBlock>[]).add(b);
        entries.add(TraceEntry(
          section: b.section,
          source: b.source,
          decision: BlockDecision.overflow,
          tokens: t,
          note: 'required block exceeded budget; kept anyway',
        ));
        warnings.add('required block "${b.source}" overflowed the budget by ${used - limit}t');
        continue;
      }
      // Optional long-form block: keep its tail, because the end of a digest is
      // the part the model is about to act on.
      final int room = math.min(effectiveCeiling, limit) - used;
      final int trimRoom = math.min(room, groupRoom);
      if (trimRoom > 120 && b.section == ContextSection.narrative && b.trimOnBudget) {
        final String cut = _estimator.truncateTail(b.text, trimRoom);
        final int cutTokens = _estimator.estimate(cut);
        used += cutTokens;
        if (group != null) categoryUsed[group] = groupUsed + cutTokens;
        (keptSections[b.section] ??= <ContextBlock>[]).add(ContextBlock(
          section: b.section,
          text: cut,
          source: b.source,
          messageId: b.messageId,
          seq: b.seq,
          order: b.order,
          afterTranscript: b.afterTranscript,
          budgetGroup: b.budgetGroup,
          pluginId: b.pluginId,
        ));
        entries.add(TraceEntry(
          section: b.section,
          source: b.source,
          decision: BlockDecision.trimmed,
          tokens: cutTokens,
          originalTokens: t,
          messageId: b.messageId,
          seq: b.seq,
          note: 'budget remaining $trimRoom${cap != null ? ' ($group cap)' : ''}',
          candidateKind: group,
          pluginId: b.pluginId,
        ));
      } else {
        final String reason = groupRoom < room ? 'category_cap:$group' : 'budget';
        entries.add(TraceEntry(
          section: b.section,
          source: b.source,
          decision: BlockDecision.dropped,
          tokens: 0,
          originalTokens: t,
          messageId: b.messageId,
          seq: b.seq,
          reason: reason,
          note: b.traceNote ?? (group != null ? '$group budget: $reason' : null),
          candidateKind: group,
          pluginId: b.pluginId,
        ));
      }
    }

    // Memory recall candidates that never became blocks (filtered by relevance,
    // limit, duplicate hash, branch, etc.) still appear in the trace so the
    // "why wasn't this used?" question has an answer.
    for (final MemoryTraceCandidate c in req.memoryDiagnostics) {
      if (c.selected) continue;
      entries.add(TraceEntry(
        section: ContextSection.narrative,
        source: c.shared ? 'mem.shared.${c.layer.name}' : 'mem.${c.layer.name}',
        decision: BlockDecision.dropped,
        tokens: 0,
        originalTokens: 0,
        note: c.reason,
        id: c.id,
        score: c.score,
        reason: c.reason,
        candidateKind: 'memory',
        originalSource: c.shared ? 'shared' : 'story',
      ));
    }

    // 4. Transcript, newest first: keep the freshest turns, drop the oldest, and
    //    trim exactly one message at the cut point.
    final List<Message> transcript = req.transcript
        .where((Message m) => m.includeInPrompt && !m.deleted)
        .toList(growable: false);
    final List<_Piece> pieces = <_Piece>[];
    final List<TraceEntry> transcriptEntries = <TraceEntry>[];

    for (int i = transcript.length - 1; i >= 0; i -= 1) {
      final Message m = transcript[i];
      final String text = m.content.trim();
      if (text.isEmpty) continue;
      final int t = _estimator.estimate(text);
      if (used + t <= limit) {
        used += t;
        pieces.insert(0, _Piece.of(m, req, text));
        transcriptEntries.add(TraceEntry(
          section: ContextSection.transcript,
          source: 'msg.${m.seq}',
          decision: BlockDecision.kept,
          tokens: t,
          messageId: m.id,
          seq: m.seq,
        ));
        continue;
      }
      final int room = limit - used;
      if (room > 120) {
        final String cut = _estimator.truncateTail(text, room);
        final int cutTokens = _estimator.estimate(cut);
        used += cutTokens;
        pieces.insert(0, _Piece.of(m, req, cut));
        transcriptEntries.add(TraceEntry(
          section: ContextSection.transcript,
          source: 'msg.${m.seq}',
          decision: BlockDecision.trimmed,
          tokens: cutTokens,
          originalTokens: t,
          messageId: m.id,
          seq: m.seq,
          note: 'budget remaining $room',
        ));
      } else {
        transcriptEntries.add(TraceEntry(
          section: ContextSection.transcript,
          source: 'msg.${m.seq}',
          decision: BlockDecision.dropped,
          tokens: 0,
          originalTokens: t,
          messageId: m.id,
          seq: m.seq,
        ));
      }
      // Everything older is out too: a gap in the middle of the history would
      // make the model think two scenes happened back to back.
      for (int j = i - 1; j >= 0; j -= 1) {
        final Message older = transcript[j];
        final String olderText = older.content.trim();
        if (olderText.isEmpty) continue;
        transcriptEntries.add(TraceEntry(
          section: ContextSection.transcript,
          source: 'msg.${older.seq}',
          decision: BlockDecision.dropped,
          tokens: 0,
          originalTokens: _estimator.estimate(olderText),
          messageId: older.id,
          seq: older.seq,
        ));
      }
      break;
    }
    entries.addAll(transcriptEntries.reversed);

    // 5. Render.
    final List<PromptMessage> messages = <PromptMessage>[];
    final String prefix = _renderPrefix(keptSections);
    if (prefix.isNotEmpty) messages.add(PromptMessage('system', prefix));

    messages.addAll(_insertAtDepth(_mergePieces(pieces), keptSections));

    // Volatile summaries (scene/arc/immediate) go after the transcript and
    // before the player's newest line, keeping the static prefix cacheable.
    final String tail = _renderTail(keptSections);
    if (tail.isNotEmpty) messages.add(PromptMessage('system', tail));

    // Player input is the last user turn, and appears exactly once — when the
    // transcript already ends on a player line the two are merged rather than
    // sent as two consecutive user turns.
    if (inputText.isNotEmpty) {
      if (messages.isNotEmpty && messages.last.role == 'user') {
        messages[messages.length - 1] = PromptMessage(
          'user',
          '${messages.last.content}\n\n$inputText',
          name: messages.last.name,
        );
      } else {
        messages.add(PromptMessage('user', inputText, name: _userName(req)));
      }
    }

    // The director note goes last: highest effective priority, still outside the
    // transcript, and after the player's line so it cannot push it out of view.
    if (noteText.isNotEmpty) {
      messages.add(PromptMessage('system', '【OOC】$noteText'));
    }

    final int cacheableTokens = prefix.isEmpty ? 0 : _estimator.estimate(prefix);
    final int totalTokens = messages.fold(
      0,
      (int a, PromptMessage m) => a + _estimator.estimate(m.content),
    );
    if (totalTokens > limit * 0.9) {
      warnings.add('context is nearly full: $totalTokens / $limit tokens');
    }
    return CompiledPrompt(
      messages: messages,
      trace: GenerationTrace(
        budgetTokens: budget,
        reservedOutputTokens: reserved,
        entries: entries,
        warnings: warnings,
        prefixHash: prefix.isEmpty
            ? ''
            : sha256.convert(utf8.encode(prefix)).toString().substring(0, 16),
        cacheableTokens: cacheableTokens,
        volatileTokens: math.max(0, totalTokens - cacheableTokens),
      ),
      stateRevision: req.state.revision,
    );
  }

  int _compare(ContextBlock a, ContextBlock b) {
    final int p = a.section.priority.compareTo(b.section.priority);
    if (p != 0) return p;
    return a.order.compareTo(b.order);
  }

  /// Concatenates the kept static blocks into the cacheable opening message.
  ///
  /// Ordered by [_Slot] then `order`: section identity decides budget priority
  /// and trace reporting, slot decides the byte layout. Keeping the two apart is
  /// what lets `before_char` lore sit right after world facts while still being
  /// reported as [ContextSection.lorebook].
  String _renderPrefix(Map<ContextSection, List<ContextBlock>> kept) {
    final List<ContextBlock> blocks = <ContextBlock>[
      for (final List<ContextBlock> list in kept.values)
        for (final ContextBlock b in list)
          if (b.atDepth == null && !b.afterTranscript) b,
    ];
    blocks.sort((ContextBlock a, ContextBlock b) {
      final int bySlot = a.slot.compareTo(b.slot);
      if (bySlot != 0) return bySlot;
      return a.order.compareTo(b.order);
    });
    return blocks
        .map((ContextBlock blk) => blk.text.trim())
        .where((String t) => t.isNotEmpty)
        .join('\n\n');
  }

  String _renderTail(Map<ContextSection, List<ContextBlock>> kept) {
    final List<ContextBlock> blocks = <ContextBlock>[
      for (final List<ContextBlock> list in kept.values)
        for (final ContextBlock b in list)
          if (b.atDepth == null && b.afterTranscript) b,
    ];
    blocks.sort((ContextBlock a, ContextBlock b) {
      final int byPriority = a.section.priority.compareTo(b.section.priority);
      if (byPriority != 0) return byPriority;
      final int bySlot = a.slot.compareTo(b.slot);
      if (bySlot != 0) return bySlot;
      return a.order.compareTo(b.order);
    });
    return blocks
        .map((ContextBlock blk) => blk.text.trim())
        .where((String t) => t.isNotEmpty)
        .join('\n\n');
  }

  /// Splices `at_depth` lore into the transcript as standalone `system` turns.
  ///
  /// Depth counts back from the end of the transcript (`1` = beside the last
  /// message). A depth deeper than the transcript falls back to "right after the
  /// transcript", never to the front: a note about the recent past must not read
  /// as ancient history.
  List<PromptMessage> _insertAtDepth(
    List<PromptMessage> transcript,
    Map<ContextSection, List<ContextBlock>> kept,
  ) {
    final Map<int, List<ContextBlock>> byDepth = <int, List<ContextBlock>>{};
    for (final List<ContextBlock> list in kept.values) {
      for (final ContextBlock b in list) {
        final int? depth = b.atDepth;
        if (depth == null) continue;
        (byDepth[depth] ??= <ContextBlock>[]).add(b);
      }
    }
    if (byDepth.isEmpty) return transcript;

    final int base = transcript.length;
    final List<PromptMessage> out = List<PromptMessage>.of(transcript);
    // Shallowest first: its insertion point is the highest index, so later
    // (deeper) inserts land below it and cannot push it around.
    final List<int> depths = byDepth.keys.toList()..sort();
    for (final int depth in depths) {
      final List<ContextBlock> group = byDepth[depth]!
        ..sort((ContextBlock a, ContextBlock b) => a.order.compareTo(b.order));
      final String text = group
          .map((ContextBlock b) => b.text.trim())
          .where((String t) => t.isNotEmpty)
          .join('\n\n');
      if (text.isEmpty) continue;
      final int raw = base - depth;
      final int pos = raw < 0 ? base : raw;
      out.insert(pos, PromptMessage('system', text));
    }
    return out;
  }

  /// Emits transcript pieces as alternating turns, merging neighbours that share
  /// a role *and* a name. Different speakers are kept separate even when both are
  /// `assistant`: collapsing two characters into one unnamed turn loses who said
  /// what, which is exactly the flattening this compiler just stopped doing.
  List<PromptMessage> _mergePieces(List<_Piece> pieces) {
    final List<PromptMessage> out = <PromptMessage>[];
    for (final _Piece p in pieces) {
      final bool mergeable = out.isNotEmpty &&
          out.last.role == p.role &&
          p.role != 'system' &&
          out.last.name == p.name;
      if (mergeable) {
        out[out.length - 1] = PromptMessage(
          out.last.role,
          '${out.last.content}\n\n${p.content}',
          name: out.last.name,
        );
      } else {
        out.add(PromptMessage(p.role, p.content, name: p.name));
      }
    }
    return out;
  }

  // --------------------------------------------------------------- macro ctx

  MacroContext _macroContext(CompileRequest req, {required bool withTime}) {
    final Character? speaker = req.activeSpeaker;
    String charName = speaker?.name.trim() ?? '';
    if (charName.isEmpty) {
      final Character? narrator = req.narrator ?? _findNarrator(req.characters);
      charName = narrator?.name.trim() ?? '';
    }
    if (charName.isEmpty) charName = '旁白';

    final Persona? persona = req.persona;
    final String personaName = persona?.name.trim() ?? '';
    final String personaDesc = persona?.description.trim() ?? '';
    final DateTime? now = withTime ? req.now : null;

    return MacroContext(
      char: charName,
      user: personaName.isEmpty ? '玩家' : personaName,
      world: req.world.title.trim(),
      persona: personaDesc.isEmpty ? (personaName.isEmpty ? '玩家' : personaName) : personaDesc,
      time: now == null ? null : _hhmm(now),
      date: now == null ? null : _ymd(now),
    );
  }

  static Character? _findNarrator(List<Character> cast) {
    for (final Character c in cast) {
      if (c.isNarrator) return c;
    }
    return null;
  }

  static String _two(int v) => v.toString().padLeft(2, '0');

  static String _hhmm(DateTime t) => '${_two(t.hour)}:${_two(t.minute)}';

  static String _ymd(DateTime t) => '${t.year}-${_two(t.month)}-${_two(t.day)}';

  static String? _userName(CompileRequest req) {
    final String name = req.persona?.name.trim() ?? '';
    return name.isEmpty ? null : name;
  }

  static String? _characterName(CompileRequest req, String? id) {
    if (id == null) return null;
    for (final Character c in req.characters) {
      if (c.id == id) {
        final String name = c.name.trim();
        return name.isEmpty ? null : name;
      }
    }
    return null;
  }

  // ------------------------------------------------------------- block builders

  List<ContextBlock> _fixedBlocks(CompileRequest req, MacroContext ctx) {
    final StorySettings s = req.settings;
    final List<ContextBlock> out = <ContextBlock>[];

    out.add(ContextBlock(
      section: ContextSection.guardrails,
      required: true,
      source: 'narrator.rules',
      slot: _Slot.guardrails,
      text: applyMacros(_guardrails(req), ctx),
    ));

    if (s.allowModelStateWrites) {
      out.add(ContextBlock(
        section: ContextSection.outputContract,
        required: true,
        source: 'state.contract',
        slot: _Slot.outputContract,
        text: applyMacros(_outputContract(req), ctx),
      ));
    } else {
      final String castContract = _castContract(req);
      out.add(ContextBlock(
        section: ContextSection.outputContract,
        source: 'state.contract',
        slot: _Slot.outputContract,
        text: applyMacros(
          '状态由用户手动维护；不要在回复里输出 ```state 代码块。'
          '${castContract.isEmpty ? '' : '\n\n$castContract'}',
          ctx,
        ),
      ));
    }

    final StyleProfile? style = req.style;
    if (style != null) {
      out.add(ContextBlock(
        section: ContextSection.styleGuide,
        source: 'style',
        slot: _Slot.styleGuide,
        text: applyMacros(_styleGuide(style), ctx),
      ));
    }

    out.add(ContextBlock(
      section: ContextSection.worldFacts,
      source: 'world',
      slot: _Slot.worldFacts,
      text: applyMacros(_worldFacts(req), ctx),
    ));

    // Knowledge is stable per scene / active speaker, so it belongs in the
    // cacheable prefix right before the state snapshot.
    final String knowledgeText = _knowledgeBlock(req);
    if (knowledgeText.isNotEmpty) {
      out.add(ContextBlock(
        section: ContextSection.worldFacts,
        source: 'knowledge.${req.activeSpeaker?.name ?? 'narrator'}',
        slot: _Slot.stateSnapshot,
        order: -2,
        text: applyMacros(knowledgeText, ctx),
        traceNote: 'speaker-scoped knowledge / secrets',
      ));
    }

    final String stateText = _stateSnapshot(req);
    final bool cacheFriendly = s.contextLayoutMode == ContextLayoutMode.cacheFriendly;
    if (stateText.isNotEmpty) {
      out.add(ContextBlock(
        section: ContextSection.stateSnapshot,
        source: 'state',
        slot: _Slot.stateSnapshot,
        // Cache-friendly layout keeps volatile state out of the static system
        // prefix (after the transcript) so the prefix stays byte-stable while
        // the transcript grows append-only.
        afterTranscript: cacheFriendly,
        text: applyMacros(stateText, ctx),
      ));
    }

    final String dynamicState = _dynamicSpeakerState(req);
    if (dynamicState.isNotEmpty) {
      out.add(ContextBlock(
        section: ContextSection.stateSnapshot,
        source: 'state.dynamic',
        slot: _Slot.stateSnapshot,
        order: 5,
        afterTranscript: cacheFriendly,
        text: applyMacros(dynamicState, ctx),
        traceNote: 'active speaker state variables',
      ));
    }

    final String outlineText = req.outlineDigest.trim();
    if (outlineText.isNotEmpty) {
      out.add(ContextBlock(
        section: ContextSection.narrative,
        source: 'outline',
        slot: _Slot.narrative,
        order: -10,
        text: applyMacros(outlineText, ctx),
      ));
    }
    final String pacing = buildPacingNote(s.pacing, hasOutline: outlineText.isNotEmpty);
    if (pacing.isNotEmpty) {
      out.add(ContextBlock(
        section: ContextSection.narrative,
        source: 'pacing',
        slot: _Slot.narrative,
        order: -9,
        text: pacing,
      ));
    }
    // Stories without an outline still deserve dramatic structure. Kept as its
    // own all-or-nothing block: under a tight budget it is dropped before the
    // transcript is trimmed, rather than consuming the transcript's room. When
    // the world has a macro outline, steer by it instead of the generic guide.
    if (outlineText.isEmpty) {
      final String worldOutline = req.world.outline.trim();
      out.add(ContextBlock(
        section: ContextSection.narrative,
        source: worldOutline.isEmpty ? 'narrative.free' : 'outline.world',
        slot: _Slot.narrative,
        order: -8,
        trimOnBudget: false,
        text: worldOutline.isEmpty
            ? buildOutlineFreeGuide(replyCount: req.storyReplyCount)
            : buildWorldOutlineGuide(
                replyCount: req.storyReplyCount,
                worldOutline: worldOutline,
              ),
        traceNote: worldOutline.isEmpty ? null : 'steered by world outline (no story outline)',
      ));
    }

    if (req.threadsDigest.trim().isNotEmpty) {
      out.add(ContextBlock(
        section: ContextSection.narrative,
        source: 'threads',
        slot: _Slot.narrative,
        text: applyMacros(req.threadsDigest.trim(), ctx),
      ));
    }

    for (int i = 0; i < req.extraSystemNotes.length; i += 1) {
      final String note = req.extraSystemNotes[i].trim();
      if (note.isEmpty) continue;
      out.add(ContextBlock(
        section: ContextSection.narrative,
        source: 'note.$i',
        slot: _Slot.authorNote,
        text: applyMacros(note, ctx),
        order: 50 + i,
      ));
    }

    // Plugin-contributed notes carry their owning plugin id so trace entries
    // and the preview can answer "which plugin put this here?".
    for (int i = 0; i < req.promptNotes.length; i += 1) {
      final PromptNote note = req.promptNotes[i];
      final String text = applyMacros(note.text.trim(), ctx);
      if (text.isEmpty) continue;
      final String pluginId = note.pluginId ?? '';
      final String pluginSource = note.source.trim();
      final String pluginTag = pluginId.isEmpty
          ? ''
          : (pluginSource.isEmpty ? pluginId : '$pluginId:$pluginSource');
      final String noteSource = note.source.trim();
      final String noteKey = noteSource.isEmpty ? '$i' : '$noteSource.$i';
      out.add(ContextBlock(
        section: ContextSection.narrative,
        source: 'note.$noteKey',
        slot: _Slot.authorNote,
        text: text,
        order: 60 + i + note.order,
        budgetGroup: 'plugin',
        pluginId: note.pluginId,
        traceNote: pluginTag.isEmpty ? null : 'plugin=$pluginTag',
      ));
    }

    // The transcript is not a static block: it renders as real chat turns below.
    return out;
  }

  /// Keyword-scans the lorebook and buckets the hits by injection position.
  ///
  /// `at_depth` entries travel as ordinary budgeted blocks but render as their
  /// own `system` message inside the transcript, so `_renderPrefix` skips them.
  List<ContextBlock> _loreBlocks(CompileRequest req, MacroContext ctx, List<String> warnings) {
    if (req.lore.isEmpty) return const <ContextBlock>[];

    // Scan the same text the model will see once: recent transcript, player
    // input, and (optionally) state/scene/present names/memory summaries so a
    // location or NPC named only in the state panel still triggers lore.
    final StringBuffer extra = StringBuffer();
    if (req.settings.lorebookScanState) {
      for (final StateGroup group in groupState(req.state)) {
        for (final StateLeaf leaf in group.leaves) {
          extra.write(' ${leaf.path} ${leaf.text}');
        }
      }
      for (final Character c in req.characters) {
        if (c.isNarrator || req.awayCharacterIds.contains(c.id)) continue;
        extra.write(' ${c.name} ${c.aliases.join(' ')}');
      }
      for (final MemoryRecord m in <MemoryRecord>[
        ...req.sharedMemories,
        ...req.memories,
      ]) {
        if (m.stale || m.isSuperseded) continue;
        extra.write(' ${m.content}');
      }
    }

    final LoreScanResult scan = scanLore(
      entries: req.lore,
      recent: req.transcript,
      playerInput: req.playerInput,
      scanDepth: req.settings.lorebookScanDepth,
      seedSeq: _seedSeq(req),
      extraText: extra.toString(),
    );

    final List<ContextBlock> out = <ContextBlock>[];
    void add(List<LoreEntry> entries, int slot, {int? atDepth}) {
      for (int i = 0; i < entries.length; i += 1) {
        final LoreEntry e = entries[i];
        out.add(ContextBlock(
          section: ContextSection.lorebook,
          source: 'lore:${e.title}',
          order: i,
          slot: slot,
          atDepth: atDepth,
          required: e.constant && e.priority >= 5,
          budgetGroup: 'lore',
          text: applyMacros('[${e.title}]\n${e.content}', ctx),
        ));
      }
    }

    for (final LoreSkip skip in scan.skipped) {
      if (skip.reason == 'probability_miss') {
        warnings.add('lore "${skip.title}" was rolled out (probability)');
      }
      out.add(ContextBlock(
        section: ContextSection.lorebook,
        source: 'lore.scan:${skip.title}',
        order: 900,
        slot: _Slot.loreAfterNote,
        text: '',
        traceNote: skip.reason,
        budgetGroup: 'lore',
        diagnosticOnly: true,
      ));
    }

    add(scan.beforeChar, _Slot.loreBeforeChar);
    add(scan.afterChar, _Slot.loreAfterChar);
    add(scan.beforeNote, _Slot.loreBeforeNote);
    add(scan.afterNote, _Slot.loreAfterNote);
    for (final int depth in scan.depths) {
      add(scan.atDepth[depth]!, 0, atDepth: depth);
    }
    return out;
  }

  /// Seed for the lore probability roll: the turn about to be generated.
  ///
  /// Same turn, same roll — a preview and the real request must agree, otherwise
  /// the panel would show lore the model never received.
  static int _seedSeq(CompileRequest req) {
    if (req.nextSeq > 0) return req.nextSeq;
    if (req.transcript.isEmpty) return 0;
    return req.transcript.last.seq + 1;
  }

  List<ContextBlock> _memoryBlocks(CompileRequest req, MacroContext ctx) {
    final List<ContextBlock> out = <ContextBlock>[];
    final Set<String> seenHashes = <String>{};

    String renderBody(MemoryRecord m, {bool withSeq = false}) {
      final String statusTag = m.needsConfirmation
          ? (m.status == MemoryStatus.pending ? '【待确认】' : '【存在冲突版本】')
          : '';
      final String seq = withSeq && m.fromSeq != null
          ? '（seq ${m.fromSeq}-${m.toSeq ?? m.fromSeq}）'
          : '';
      final String content = m.content.trim().replaceAll('\n', '\n  ');
      return applyMacros('· $statusTag$content$seq', ctx);
    }

    int layerOrder(MemoryLayer layer) => switch (layer) {
          MemoryLayer.canon => 0,
          MemoryLayer.arc => 1,
          MemoryLayer.scene => 2,
          MemoryLayer.immediate => 3,
        };

    final List<MemoryRecord> shared = <MemoryRecord>[];
    for (final MemoryRecord m in req.sharedMemories) {
      if (m.stale || m.isSuperseded) continue;
      if (m.cognition == CognitionLayer.character &&
          (req.activeSpeaker == null || m.characterId != req.activeSpeaker!.id)) {
        continue;
      }
      if (m.cognition == CognitionLayer.character &&
          m.characterId != null &&
          req.awayCharacterIds.contains(m.characterId)) {
        continue;
      }
      if (!seenHashes.add(m.contentHash)) continue;
      shared.add(m);
    }
    shared.sort((MemoryRecord a, MemoryRecord b) {
      final int byLayer = layerOrder(a.layer).compareTo(layerOrder(b.layer));
      if (byLayer != 0) return byLayer;
      return a.createdAt.compareTo(b.createdAt);
    });
    for (int i = 0; i < shared.length; i += 1) {
      final MemoryRecord m = shared[i];
      final bool stablePrefix = m.layer == MemoryLayer.canon || m.pinned;
      final String body = renderBody(m);
      out.add(ContextBlock(
        section: ContextSection.narrative,
        source: 'mem.shared.${m.layer.name}',
        order: i,
        slot: _Slot.narrative,
        budgetGroup: 'memory',
        afterTranscript: !stablePrefix,
        text: i == 0 ? '【角色长期记忆（跨故事共享）】\n$body' : body,
        traceNote: 'shared from ${m.ownerCharacterId ?? 'character'}',
      ));
    }

    final List<MemoryRecord> storyMemories = <MemoryRecord>[];
    for (final MemoryRecord m in req.memories) {
      if (m.stale || m.isSuperseded) continue;
      if (m.cognition == CognitionLayer.character &&
          m.characterId != null &&
          req.awayCharacterIds.contains(m.characterId)) {
        continue;
      }
      if (!seenHashes.add(m.contentHash)) continue;
      storyMemories.add(m);
    }
    storyMemories.sort((MemoryRecord a, MemoryRecord b) {
      final int byLayer = layerOrder(a.layer).compareTo(layerOrder(b.layer));
      if (byLayer != 0) return byLayer;
      final int byPinned = (b.pinned ? 1 : 0).compareTo(a.pinned ? 1 : 0);
      if (byPinned != 0) return byPinned;
      final int byImportance = b.importance.compareTo(a.importance);
      if (byImportance != 0) return byImportance;
      return (a.fromSeq ?? 0).compareTo(b.fromSeq ?? 0);
    });

    bool canonHeaderEmitted = false;
    String? lastHeaderLayer;
    for (int i = 0; i < storyMemories.length; i += 1) {
      final MemoryRecord m = storyMemories[i];
      final bool stablePrefix = m.layer == MemoryLayer.canon || m.pinned;
      final String? header = m.layer == MemoryLayer.canon
          ? (canonHeaderEmitted ? null : '【正史（用户确认，不可违背）】')
          : m.layer == MemoryLayer.arc
              ? (lastHeaderLayer == 'arc' ? null : '【故事弧摘要】')
              : m.layer == MemoryLayer.scene
                  ? (lastHeaderLayer == 'scene' ? null : '【场景摘要】')
                  : m.layer == MemoryLayer.immediate
                      ? (lastHeaderLayer == 'immediate' ? null : '【最近交流摘要】')
                      : null;
      if (m.layer == MemoryLayer.canon) {
        canonHeaderEmitted = true;
      } else {
        lastHeaderLayer = m.layer.name;
      }
      final String body = renderBody(m, withSeq: true);
      out.add(ContextBlock(
        section: ContextSection.narrative,
        source: 'mem.${m.layer.name}',
        order: 10 + i,
        slot: _Slot.narrative,
        budgetGroup: 'memory',
        afterTranscript: !stablePrefix,
        text: header == null ? body : '$header\n$body',
        traceNote: m.pinned ? 'pinned' : null,
      ));
    }
    return out;
  }

  // --------------------------------------------------------------- renderers

  String _guardrails(CompileRequest req) {
    final StringBuffer b = StringBuffer();
    b.writeln('你是一部互动小说的叙述引擎。规则：');
    b.writeln('1. 只输出故事文本，不要解释、不要道歉、不要提及规则或模型。');
    b.writeln('2. 不替玩家角色做决定、不写玩家角色的内心独白。');
    b.writeln('3. 保持 ${req.settings.narratorVoice == NarratorVoice.secondPerson ? '第二人称' : '第三人称'} 视角。');
    // Craft rules aimed at the recurring complaints about model RP prose:
    // metronome sentences, told-not-shown emotions, recycled imagery, and
    // endings that summarize instead of handing the beat back to the player.
    b.writeln('4. 句式长短交错，避免连续段落用同一种开头；用动作与细节呈现情绪，少用形容词直接断言情绪。');
    b.writeln('5. 不重复最近几回合出现过的意象、比喻与措辞；玩家已知的事实不要再复述。');
    b.writeln('6. 结尾停在一个可回应的动作、话语或悬念上，把下一步留给玩家；不要总结或预告后续剧情。');
    int n = 7;
    b.writeln('$n. 角色一致性优先：姓名、别名、身份、外貌、关系、目标、禁区与口吻须与前文和档案一致，核心角色不可被配角顶替；冲突时以世界规则、世界大纲和已提交状态为准。');
    n += 1;
    b.writeln('$n. 信息权限：每个角色只知道其知识范围与亲眼所见，不得让配角全知；冲突时按「当前状态快照 > 正史/角色设定 > 场景与剧情摘要」的优先级判断，较新的已提交状态覆盖旧摘要。');
    n += 1;
    b.writeln('$n. 已离场/不在场的角色不主动出场、不隔空喊话；需要其出现时先用合理理由让其返回，或以电话/传讯等符合世界观的方式交代。');
    n += 1;
    final List<String> banned = req.style?.bannedPhrases ?? const <String>[];
    if (banned.isNotEmpty) {
      b.writeln('$n. 禁止出现：${banned.join('、')}。');
      n += 1;
    }
    final List<String> forbidden = <String>[
      for (final Character c in req.characters) ...c.forbidden,
    ];
    if (forbidden.isNotEmpty) {
      b.writeln('$n. 角色行为禁区：${forbidden.join('；')}。');
    }
    return b.toString().trimRight();
  }

  String _outputContract(CompileRequest req) {
    final String cast = _castContract(req);
    final String examplePath = req.characters.isEmpty
        ? 'scene.weather'
        : 'characters.${req.characters.first.id}.mood';
    final String revisionLine = req.settings.contextLayoutMode == ContextLayoutMode.cacheFriendly
        ? '当前状态版本见下方状态快照（请以其中的 v 版本为 baseRevision）。'
        : '当前状态版本：${req.state.revision}（请以此为 baseRevision）。';
    return '''
如果本回合改变了世界事实（位置、伤势、物品、关系、时间、秘密揭露等），在正文之后追加一个状态块：

```state
{"ops":[{"kind":"set","path":"$examplePath","value":"警惕","reason":"她开始怀疑你"}]}
```

允许的 kind：set / merge / remove / increment / append / appendUnique。
path 只能使用字母、数字、下划线与短横线组成的层级路径。
角色状态请使用规范前缀 `characters.<角色ID>`（例如 `characters.<id>.mood`），旧的名字路径仍可读取但不要新写。
$revisionLine
若没有事实变化，不要输出代码块。${cast.isEmpty ? '' : '\n\n$cast'}''';
  }

  String _castContract(CompileRequest req) {
    if (req.settings.characterIntakeMode == CharacterIntakeMode.off) return '';
    return '''
如果剧情中首次出现了一个值得保留的新角色，可以在正文之后追加一个角色提议块：

```cast
{"create":[{"name":"角色名","role":"身份/叙事功能","persona":"第二人称人设","appearance":"外貌","speechStyle":"说话方式","background":"背景","goals":["目标"],"aliases":["别名"],"importance":2,"reason":"为什么值得加入角色卡","evidence":"正文中首次出场的一句原文"}]}
```

规则：
- 只提议剧情中已经明确出场、后续可能继续使用的非玩家角色；
- 已有角色（包括别名）不要重复提议；
- 一次最多 2 个新角色；没有新角色就不要输出该块；
- evidence 必须是正文中出现的原句片段，不得编造；
- 不要输出其他文字。''';
  }

  String _styleGuide(StyleProfile style) => buildStyleGuide(style);

  String _worldFacts(CompileRequest req) {
    final World w = req.world;
    final StringBuffer b = StringBuffer();
    b.writeln('# 世界观：${w.title}');
    if (w.premise.isNotEmpty) b.writeln('前提：${w.premise}');
    if (w.setting.isNotEmpty) b.writeln('设定：${w.setting}');
    if (w.tone.isNotEmpty) b.writeln('基调：${w.tone}');
    if (w.rules.isNotEmpty) b.writeln('规则：${w.rules}');
    if (w.outline.isNotEmpty) {
      b.writeln('\n## 世界大纲（主线与不可偏离的世界事实）');
      b.writeln(CastDossier.clip(w.outline, CastDossier.worldOutlineLimit));
    }

    final Character? narrator = req.narrator;
    if (narrator != null) {
      b.writeln('\n叙述者：${narrator.name}${narrator.persona.isEmpty ? '' : ' — ${narrator.persona}'}');
    }
    if (req.persona != null) {
      final Persona p = req.persona!;
      b.writeln('\n玩家角色：${p.name}'
          '${p.description.isEmpty ? '' : ' — ${p.description}'}'
          '${p.appearance.isEmpty ? '' : '｜外貌：${CastDossier.clip(p.appearance, 180)}'}'
          '${p.pronouns.isEmpty ? '' : '｜代词：${p.pronouns}'}'
          '${p.speechStyle.isEmpty ? '' : '｜说话方式：${CastDossier.clip(p.speechStyle, 140)}'}');
    }
    final List<Character> cast = CastDossier.ranked(req.characters);
    if (cast.isNotEmpty) {
      b.writeln('\n登场角色（按重要度排序；姓名、别名、外貌、禁区与口吻必须全程一致）：');
      final Character? speaker = req.activeSpeaker;
      bool isAway(Character c) => req.awayCharacterIds.contains(c.id);
      String lineFor(Character c, {bool full = true, bool withExamples = true}) {
        if (isAway(c)) {
          return '【离场/不在场】${CastDossier.compact(c)}（本回合不主动出场）';
        }
        return full
            ? CastDossier.full(c, withExamples: withExamples)
            : CastDossier.compact(c);
      }

      if (speaker != null && cast.any((Character c) => c.id == speaker.id)) {
        b.writeln('【本回合主视角角色 — 必须保持其口吻与行为逻辑】');
        b.writeln(lineFor(speaker, withExamples: true));
        for (final Character c in cast) {
          if (c.id == speaker.id) continue;
          if (c.importance >= 4) {
            b.writeln(lineFor(c, withExamples: c.importance >= 5));
          } else {
            b.writeln(lineFor(c, full: false));
          }
        }
      } else {
        int expanded = 0;
        for (final Character c in cast) {
          final bool full = c.importance >= 4 && expanded < 3 && !isAway(c);
          if (full) {
            expanded += 1;
            b.writeln(lineFor(c, withExamples: c.importance >= 4 && expanded <= 2));
          } else {
            b.writeln(lineFor(c, full: false));
          }
        }
      }
      final Character? speakerLine = req.activeSpeaker;
      if (speakerLine != null) {
        b.writeln('\n本回合视角人物：${speakerLine.name}（其余角色仍须保持各自独立人格，不得被其同化）');
      }
    } else if (req.activeSpeaker != null) {
      b.writeln('\n本回合视角人物：${req.activeSpeaker!.name}');
    }
    return b.toString().trimRight();
  }

  String _stateSnapshot(CompileRequest req) {
    final StoryState st = req.state;
    if (st.root.isEmpty) return '';
    final List<StateGroup> groups = groupState(st);
    if (groups.isEmpty) return '';
    final Character? speaker = req.activeSpeaker;
    final int leafLimit = 60;
    final List<String> lines = <String>[];
    // Prioritise what the narrator needs this turn: scene, speaker variables,
    // then inventory and everything else. Every line still carries its real
    // patchable path.
    int priority(StateLeaf leaf) {
      final String p = leaf.path;
      if (p.startsWith('scene.') || p == 'scene') return 0;
      if (speaker != null) {
        final List<String> prefixes = CharacterStateResolver.candidatePrefixes(speaker);
        if (prefixes.any((String pre) => p == pre || p.startsWith('$pre.'))) return 1;
      }
      if (p.startsWith('inventory.') || p.startsWith('items.')) return 2;
      return 3;
    }

    final List<StateLeaf> allLeaves = <StateLeaf>[
      for (final StateGroup g in groups) ...g.leaves,
    ];
    final Map<String, int> originalIndex = <String, int>{
      for (int i = 0; i < allLeaves.length; i += 1) allLeaves[i].path: i,
    };
    final List<StateLeaf> ordered = List<StateLeaf>.of(allLeaves)
      ..sort((StateLeaf a, StateLeaf b) {
        final int byPriority = priority(a).compareTo(priority(b));
        if (byPriority != 0) return byPriority;
        return (originalIndex[a.path] ?? 0).compareTo(originalIndex[b.path] ?? 0);
      });
    final List<StateLeaf> kept = ordered.take(leafLimit).toList(growable: false);
    final Set<String> keptPaths = kept.map((StateLeaf e) => e.path).toSet();
    for (final StateGroup group in groups) {
      final List<StateLeaf> groupLeaves = group.leaves
          .where((StateLeaf leaf) => keptPaths.contains(leaf.path))
          .toList(growable: false);
      if (groupLeaves.isEmpty) continue;
      lines.add('## ${group.label}');
      for (final StateLeaf leaf in groupLeaves) {
        // `path: value` — the path is what the model has to echo back in a
        // patch, so it is never traded for a prettier label.
        lines.add('- ${leaf.path}: ${leaf.text}');
      }
    }
    final StringBuffer out = StringBuffer('# 当前世界状态（v${st.revision}）');
    if (allLeaves.length > kept.length) {
      out.write('\n（状态共 ${allLeaves.length} 项，此处仅列出前 ${kept.length} 项；其余仍可读取/回写）');
    }
    if (lines.isNotEmpty) out.write('\n${lines.join('\n')}');
    return out.toString();
  }

  /// Knowledge/secrets scoped to the active speaker. Other characters' private
  /// knowledge never enters the prompt; objective facts are already in world
  /// facts / state.
  String _knowledgeBlock(CompileRequest req) {
    final Character? speaker = req.activeSpeaker;
    if (speaker == null || req.knowledge.isEmpty) return '';
    final List<KnowledgeEntry> own = req.knowledge
        .where((KnowledgeEntry k) => k.characterId == speaker.id)
        .toList(growable: false);
    if (own.isEmpty) return '';
    final StringBuffer b = StringBuffer();
    b.writeln('# ${speaker.name} 的知识与认知（仅该角色知晓，其他角色不得无故引用）');
    for (final KnowledgeEntry k in own.take(24)) {
      final String certainty = (k.certainty * 100).round().toString();
      final String secretTag = k.secret ? '【秘密·不可主动暴露】' : '';
      final String subject = k.subject.trim().isEmpty ? '' : '${k.subject}：';
      b.writeln('- $secretTag[$certainty%] $subject${k.statement}'
          '${k.knownSinceSeq == null ? '' : '（seq ${k.knownSinceSeq} 起）'}');
    }
    return b.toString().trimRight();
  }

  /// Current dynamic values for the active speaker, pulled from the state tree
  /// (e.g. `characters.<name|id>.*`). State wins over stale summaries.
  String _dynamicSpeakerState(CompileRequest req) {
    final Character? speaker = req.activeSpeaker;
    if (speaker == null) return '';
    final String? prefix = CharacterStateResolver.findPrefix(req.state, speaker);
    if (prefix == null) return '';
    final Object? node = req.state.read(prefix);
    if (node == null) return '';
    final List<String> lines = <String>[];
    void walk(Object? value, String path) {
      if (value is Map) {
        for (final MapEntry<Object?, Object?> e in value.entries) {
          walk(e.value, '$path.${e.key}');
        }
      } else if (value is List) {
        lines.add('- $path: ${value.join('、')}');
      } else if (value != null) {
        lines.add('- $path: $value');
      }
    }

    walk(node, prefix);
    if (lines.isEmpty) return '';
    return '# 本回合视角角色当前状态（${speaker.name}，以状态为准，覆盖旧摘要）\n'
        '${lines.take(20).join('\n')}';
  }
}

/// One transcript message on its way to the wire, after role mapping and budget
/// decisions but before neighbour merging.
class _Piece {
  const _Piece(this.role, this.name, this.content);

  factory _Piece.of(Message m, CompileRequest req, String content) {
    switch (m.role) {
      case MessageRole.user:
        return _Piece('user', ContextCompiler._userName(req), content);
      case MessageRole.narrator:
        return _Piece('assistant', null, content);
      case MessageRole.character:
        return _Piece('assistant', ContextCompiler._characterName(req, m.characterId), content);
      case MessageRole.system:
        return _Piece('system', null, content);
    }
  }

  final String role;
  final String? name;
  final String content;
}

/// Rendering the style guide is a pure function so the editor can preview
/// exactly the text the model will receive, byte for byte.
///
/// Order matters: hard constraints (pov/tense/bans) come before taste notes,
/// because a model that drifts into first person will not be rescued by a
/// rhythm hint further down.
String buildStyleGuide(StyleProfile style) {
  final StringBuffer b = StringBuffer('写作风格：${style.name}');
  b.writeln('\n视角：${_povLabel(style.pov)}；时态：${_tenseLabel(style.tense)}');
  if (style.narrativeStyle.isNotEmpty) b.writeln('叙述：${style.narrativeStyle}');
  if (style.dialogueStyle.isNotEmpty) b.writeln('对白：${style.dialogueStyle}');
  if (style.sceneStyle.isNotEmpty) b.writeln('场景：${style.sceneStyle}');
  if (style.sentenceRhythm.isNotEmpty) b.writeln('句式节奏：${style.sentenceRhythm}');
  if (style.bannedPhrases.isNotEmpty) {
    b.writeln('禁止出现：${style.bannedPhrases.map((String p) => '「$p」').join('、')}');
  }
  final List<StyleSample> samples = style.samples.where((StyleSample s) => s.weight > 0).toList()
    ..sort((StyleSample a, StyleSample b) {
      if (a.isComposite != b.isComposite) return a.isComposite ? -1 : 1;
      return b.weight.compareTo(a.weight);
    });
  if (samples.isNotEmpty) {
    b.writeln('\n范例（模仿语感与节奏，不要照抄其中的事件与专名）：');
    for (final StyleSample s in samples.take(3)) {
      final String tag = s.kinds.map(_kindLabel).join('+');
      final String note = s.note.isEmpty ? '' : '（${s.note}）';
      b.writeln('· [$tag]$note ${s.text.trim()}');
    }
  }
  b.writeln('\n以上风格要求优先于你的默认写作习惯；与世界观冲突时以世界观设定为准。');
  return b.toString().trimRight();
}

/// Pacing directive for the 1..10 story-speed knob. 5 is neutral and produces
/// no text, so stories that never touched the setting keep their prompt
/// unchanged. With an outline the speed governs node completion; without one
/// it still steers overall scene pacing.
String buildPacingNote(int pacing, {required bool hasOutline}) {
  if (pacing == 5) return '';
  final String level;
  final String outlineRule;
  final String plainRule;
  if (pacing <= 2) {
    level = '极慢';
    outlineRule = '每回合只让当前节点微微前进：大量描写、对话与氛围铺垫，节点可以横跨很多回合，绝不急于完成。';
    plainRule = '剧情极慢展开：专注描写、对话与氛围，一个场景可以持续多个回合，不要主动转场或跳过时间。';
  } else if (pacing <= 4) {
    level = '偏慢';
    outlineRule = '放慢推进：每回合只推进当前节点的一小部分，多用细节与对话铺垫，节点完成应当少见。';
    plainRule = '剧情放慢展开：多铺垫、多细节，场景切换与时间跳跃要克制。';
  } else if (pacing <= 7) {
    level = '偏快';
    outlineRule = '加快推进：每回合让当前节点有可见的实质进展，减少铺陈，尽快把节点推向完成。';
    plainRule = '剧情加快展开：减少铺陈，每回合给出实质进展，果断转场。';
  } else if (pacing <= 9) {
    level = '快';
    outlineRule = '快速推进：每回合完成当前节点的大部分剧情，通常一到两个回合就应完成一个节点并进入下一个。';
    plainRule = '剧情快速推进：少铺垫、快转场，每回合都要发生实质事件，允许合理的时间跳跃。';
  } else {
    level = '极快';
    outlineRule = '极速推进：争取每回合完成当前节点并自然开启下一个节点，必要时用简练的时间跳跃压缩过程。';
    plainRule = '剧情极速推进：每回合发生关键事件并大幅跨越时间，用简练的过渡压缩一切过程。';
  }
  return '【推进速度】当前 $pacing/10（$level）。${hasOutline ? outlineRule : plainRule}';
}

/// Narrative guidance for stories without an outline.
///
/// With an outline the narrator gets node-level steering; without one it used
/// to get only the generic guardrails, which made long sessions drift or stall.
/// This block supplies a lightweight three-act phase hint plus concrete craft
/// instructions, while keeping the player's choices as the top priority.
String buildOutlineFreeGuide({required int replyCount}) {
  final int turn = replyCount < 0 ? 0 : replyCount;
  final String phase;
  if (turn <= 1) {
    phase = '开局：用具体场景与一个可行动的目标把玩家拉进故事，先展示而不是倾倒全部设定。';
  } else if (turn <= 8) {
    phase = '展开：让角色目标与玩家选择产生摩擦，推进至少一条冲突，并埋下一到两个可回收的细节。';
  } else if (turn <= 20) {
    phase = '深化：提高代价或让旧线索反转，推动一段关系发生变化，避免原地打转。';
  } else {
    phase = '推进新章：阶段性收束一个矛盾并开启新的问题，或转入新场景，让故事保持新鲜感。';
  }
  return '【无大纲叙事引导】这个故事没有预设大纲。以玩家的选择为最高优先级，同时保持故事张力。\n'
      '当前阶段（第 ${turn + 1} 回合）：$phase\n'
      '每 3–5 回合至少让局势发生一次不可逆变化（新信息、关系变化、资源得失或地点转移）；'
      '让角色有自己的目标与主动性；结尾留一个具体、可回应的钩子，不要总结或替玩家做决定。';
}

/// Narrative guidance for stories that have no story outline of their own but
/// whose world carries a macro outline. Keeps the world outline as the main
/// through-line and adds phase-appropriate pacing without duplicating it.
String buildWorldOutlineGuide({required int replyCount, required String worldOutline}) {
  final int turn = replyCount < 0 ? 0 : replyCount;
  final String phase;
  if (turn <= 1) {
    phase = '开局：从世界大纲中选取最贴近玩家起点的约束或阶段切入，展示一个具体场景与可行动目标。';
  } else if (turn <= 8) {
    phase = '展开：让角色与势力围绕世界大纲的主线产生摩擦，推进其中一条线索并埋下可回收细节。';
  } else if (turn <= 20) {
    phase = '深化：提高代价或让旧线索反转，确保剧情仍在世界大纲的阶段/约束之内。';
  } else {
    phase = '推进新章：收束一个阶段并进入世界大纲的下一个阶段，或转入新场景保持张力。';
  }
  return '【世界大纲引导】当前故事没有独立故事大纲，请以世界大纲为主线推进，不得改写世界规则或世界大纲的核心事实。\n'
      '当前阶段（第 ${turn + 1} 回合）：$phase\n'
      '世界大纲摘要：${CastDossier.clip(worldOutline, 600)}\n'
      '每 3–5 回合至少让局势发生一次不可逆变化；角色须有自身目标；结尾留一个具体、可回应的钩子。';
}

String _povLabel(StylePov pov) => switch (pov) {
      StylePov.firstPerson => '第一人称',
      StylePov.secondPerson => '第二人称（"你"）',
      StylePov.thirdPerson => '第三人称',
    };

String _tenseLabel(StyleTense tense) => switch (tense) {
      StyleTense.past => '过去时',
      StyleTense.present => '现在时',
    };

String styleKindLabel(SampleKind kind) => _kindLabel(kind);

String _kindLabel(SampleKind kind) => switch (kind) {
      SampleKind.story => '叙述',
      SampleKind.dialogue => '对白',
      SampleKind.scene => '场景',
    };
