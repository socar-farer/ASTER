import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import '../domain/memory.dart';
import '../domain/message.dart';
import '../domain/narrative_segments.dart';
import '../domain/preset_plan.dart';
import '../domain/story.dart';
import '../domain/story_state.dart';
import '../domain/style.dart';
import '../domain/world.dart';
import 'cast_dossier.dart';
import 'character_state.dart';
import '../text/regex_pipeline.dart';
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
  ooc(9, 'director note (OOC)'),
  character(4, 'character card'),
  contract(2, 'contract'),
  prefill(0, 'prefill');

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
    this.role,
    this.injectionOrder = 0,
    this.protectedBlock = false,
  });

  final ContextSection section;

  /// Explicit role for structured injection (`system`/`user`/`assistant`).
  /// Null keeps the legacy behaviour (prefix / depth notes are `system`).
  final String? role;

  /// SillyTavern `injection_order` within a depth slot (lower goes first).
  final int injectionOrder;

  /// Lore / card budget-protection flag (structured path uses it directly).
  final bool protectedBlock;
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
    this.identifier,
    this.role,
    this.depth,
    this.protectedBlock = false,
    this.temporarilyDisabled = false,
  });

  final String? identifier;
  final String? role;
  final int? depth;
  final bool protectedBlock;
  final bool temporarilyDisabled;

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
        if (identifier != null) 'identifier': identifier,
        if (role != null) 'role': role,
        if (depth != null) 'depth': depth,
        if (protectedBlock) 'protectedBlock': true,
        if (temporarilyDisabled) 'temporarilyDisabled': true,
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
      identifier: j['identifier']?.toString(),
      role: j['role']?.toString(),
      depth: (j['depth'] as num?)?.toInt(),
      protectedBlock: j['protectedBlock'] == true,
      temporarilyDisabled: j['temporarilyDisabled'] == true,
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
    this.loreTargetBudget = 0,
    this.loreUsedTokens = 0,
    this.loreProtectedTokens = 0,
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

  /// P-05 soft target budget for lorebook and actual kept/protected totals.
  final int loreTargetBudget;
  final int loreUsedTokens;
  final int loreProtectedTokens;

  int tokensFor(BlockDecision d) => entries
      .where((TraceEntry e) => e.decision == d)
      .fold(0, (int a, TraceEntry e) => a + e.tokens);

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
        if (loreTargetBudget > 0) 'loreTargetBudget': loreTargetBudget,
        if (loreUsedTokens > 0) 'loreUsedTokens': loreUsedTokens,
        if (loreProtectedTokens > 0) 'loreProtectedTokens': loreProtectedTokens,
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
        for (final Object? w
            in (j['warnings'] is List ? j['warnings']! as List : const <Object?>[]))
          w.toString(),
      ],
      prefixHash: (j['prefixHash'] ?? '').toString(),
      cacheableTokens: (j['cacheableTokens'] as num?)?.toInt() ?? 0,
      volatileTokens: (j['volatileTokens'] as num?)?.toInt() ?? 0,
      loreTargetBudget: (j['loreTargetBudget'] as num?)?.toInt() ?? 0,
      loreUsedTokens: (j['loreUsedTokens'] as num?)?.toInt() ?? 0,
      loreProtectedTokens: (j['loreProtectedTokens'] as num?)?.toInt() ?? 0,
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
        loreTargetBudget: loreTargetBudget,
        loreUsedTokens: loreUsedTokens,
        loreProtectedTokens: loreProtectedTokens,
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
      final int dropped = entries
          .where((TraceEntry e) => e.section == s && e.decision != BlockDecision.kept)
          .length;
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

/// One row in the real-time prompt structure panel (including rows that were
/// disabled, dropped by budget or never sent).
class CompiledPromptItem {
  const CompiledPromptItem({
    required this.identifier,
    required this.label,
    required this.source,
    required this.kind,
    required this.role,
    required this.text,
    required this.tokens,
    this.originalTokens,
    this.depth,
    this.injectionOrder,
    required this.decision,
    this.reason,
    this.protectedBlock = false,
    this.temporarilyDisabled = false,
    this.messageId,
    this.seq,
    this.name,
    this.beforeText,
    this.regexHitCount = 0,
    this.regexRuleCount = 0,
    this.loreEntryId,
    this.reasonDetail,
  });

  final String identifier;
  final String label;
  final String source;
  final String kind;
  final String role;
  final String text;
  final int tokens;
  final int? originalTokens;
  final int? depth;
  final int? injectionOrder;
  final BlockDecision decision;
  final String? reason;
  final bool protectedBlock;
  final bool temporarilyDisabled;
  final String? messageId;
  final int? seq;
  final String? name;

  /// Pre-regex/pre-filter text for the prompt panel before/after comparison.
  final String? beforeText;
  final int regexHitCount;
  final int regexRuleCount;
  final String? loreEntryId;
  final String? reasonDetail;

  PromptMessage toMessage() => PromptMessage(role, text, name: name);

  Map<String, Object?> toJson() => <String, Object?>{
        'identifier': identifier,
        'label': label,
        'source': source,
        'kind': kind,
        'role': role,
        'text': text,
        'tokens': tokens,
        if (originalTokens != null) 'originalTokens': originalTokens,
        if (depth != null) 'depth': depth,
        if (injectionOrder != null) 'injectionOrder': injectionOrder,
        'decision': decision.name,
        if (reason != null) 'reason': reason,
        if (protectedBlock) 'protectedBlock': true,
        if (temporarilyDisabled) 'temporarilyDisabled': true,
        if (messageId != null) 'messageId': messageId,
        if (seq != null) 'seq': seq,
        if (name != null) 'name': name,
        if (beforeText != null) 'beforeText': beforeText,
        if (regexHitCount > 0) 'regexHitCount': regexHitCount,
        if (regexRuleCount > 0) 'regexRuleCount': regexRuleCount,
        if (loreEntryId != null) 'loreEntryId': loreEntryId,
        if (reasonDetail != null) 'reasonDetail': reasonDetail,
      };

  static CompiledPromptItem fromJson(Map<String, Object?> j) => CompiledPromptItem(
        identifier: (j['identifier'] ?? '').toString(),
        label: (j['label'] ?? '').toString(),
        source: (j['source'] ?? '').toString(),
        kind: (j['kind'] ?? '').toString(),
        role: (j['role'] ?? 'system').toString(),
        text: (j['text'] ?? '').toString(),
        tokens: (j['tokens'] as num?)?.toInt() ?? 0,
        originalTokens: (j['originalTokens'] as num?)?.toInt(),
        depth: (j['depth'] as num?)?.toInt(),
        injectionOrder: (j['injectionOrder'] as num?)?.toInt(),
        decision: BlockDecision.values.firstWhere(
          (BlockDecision d) => d.name == j['decision']?.toString(),
          orElse: () => BlockDecision.dropped,
        ),
        reason: j['reason']?.toString(),
        protectedBlock: j['protectedBlock'] == true,
        temporarilyDisabled: j['temporarilyDisabled'] == true,
        messageId: j['messageId']?.toString(),
        seq: (j['seq'] as num?)?.toInt(),
        name: j['name']?.toString(),
        beforeText: j['beforeText']?.toString(),
        regexHitCount: (j['regexHitCount'] as num?)?.toInt() ?? 0,
        regexRuleCount: (j['regexRuleCount'] as num?)?.toInt() ?? 0,
        loreEntryId: j['loreEntryId']?.toString(),
        reasonDetail: j['reasonDetail']?.toString(),
      );
}

/// Raw SillyTavern character-card prompt fields, supplied by the session layer
/// so `ContextCompiler` stays pure Dart and never guesses card fields from
/// character background / creator notes.
class CharacterPromptFields {
  const CharacterPromptFields({
    required this.name,
    this.description = '',
    this.personality = '',
    this.scenario = '',
    this.mesExample = '',
    this.systemPrompt = '',
    this.postHistoryInstructions = '',
    this.depthPrompt = '',
    this.depthPromptDepth,
    this.depthPromptRole,
    this.postHistoryDepth,
    this.postHistoryRole,
    this.creatorNotes = '',
  });
  final String name;
  final String description;
  final String personality;
  final String scenario;
  final String mesExample;
  final String systemPrompt;
  final String postHistoryInstructions;
  final String depthPrompt;
  final int? depthPromptDepth;
  final String? depthPromptRole;
  final int? postHistoryDepth;
  final String? postHistoryRole;

  /// Opt-in only: session passes creator_notes here ONLY when the user enabled
  /// 「将作者说明作为提示注入」 (defaults to empty so it never leaks).
  final String creatorNotes;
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
    this.presetPlan,
    this.primaryCard,
    this.disabledPresetBlockIds = const <String>{},
    this.disabledBlockSources = const <String>{},
    this.providerNativePrefill = false,
    this.branchVariables = const <String, Object?>{},
    this.macroSeed = 0,
    this.isGroupChat = false,
    this.loreIgnoreProbabilityIds = const <String>{},
    this.loreIgnoreAllProbability = false,
    this.promptRegexRules = const <RegexRule>[],
    this.loreRegexRules = const <RegexRule>[],
  });

  final Map<String, Object?> branchVariables;
  final int macroSeed;
  final bool isGroupChat;
  final Set<String> loreIgnoreProbabilityIds;
  final bool loreIgnoreAllProbability;
  final List<RegexRule> promptRegexRules;
  final List<RegexRule> loreRegexRules;

  /// Resolved preset prompt-order plan. Non-null switches the compiler to the
  /// structured (`prompt_order` + marker anchors + depth pool) assembly path.
  final PresetPromptPlan? presetPlan;

  /// Primary character card prompt fields (SillyTavern semantics).
  final CharacterPromptFields? primaryCard;

  /// In-memory temporary disables by preset block identifier (never persisted).
  final Set<String> disabledPresetBlockIds;

  /// In-memory temporary disables by source / identifier for non-preset blocks.
  final Set<String> disabledBlockSources;

  /// Whether the provider natively supports assistant prefill (e.g. Anthropic).
  final bool providerNativePrefill;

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
    this.items = const <CompiledPromptItem>[],
    this.missingMarkers = const <String>[],
    this.prefillText = '',
    this.prefillMapped = false,
    this.macroSnapshot,
  });

  final List<PromptMessage> messages;
  final GenerationTrace trace;

  /// Ordered panel rows; `kept`/`trimmed` rows map 1:1 onto [messages] in the
  /// structured path.
  final List<CompiledPromptItem> items;
  final List<String> missingMarkers;
  final String prefillText;
  final bool prefillMapped;
  final MacroSnapshot? macroSnapshot;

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
  const ContextCompiler({TokenEstimator estimator = const TokenEstimator()})
      : _estimator = estimator;

  final TokenEstimator _estimator;

  CompiledPrompt compile(CompileRequest req) {
    final MacroRuntimeState macroState = MacroRuntimeState(
      initialVariables: req.branchVariables,
      seed: req.macroSeed,
      now: req.now ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    );
    if (req.presetPlan != null || req.settings.promptMode == PromptMode.tavernCompat) {
      return _compileStructured(req, macroState);
    }
    final int budget = req.settings.maxContextTokens;
    final int reserved = req.settings.reservedOutputTokens;
    final int limit = math.max(200, budget - reserved);

    final List<TraceEntry> entries = <TraceEntry>[];
    final List<String> warnings = <String>[];

    // Static text gets identity macros; time/date stay unresolved here on
    // purpose so the cacheable prefix cannot drift between turns.
    final MacroContext prefixCtx = _macroContext(req, withTime: false, state: macroState);
    final MacroContext tailCtx = _macroContext(req, withTime: true, state: macroState);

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
        warnings.add('player input and director note alone use ${inputTokens + noteTokens}t '
            'of the ${limit}t input budget');
      }
    }

    // 3. Static blocks, in priority order.
    //
    // Transcript protection: the transcript reserve is carved out *before*
    // optional blocks compete, so memory/lore/plugin blocks can never evict the
    // whole recent conversation. The reserve only applies when there is a
    // transcript to protect; an empty history should not idle budget.
    final bool hasTranscript = req.transcript.any(
        (Message m) => m.includeInPrompt && !m.deleted && cleanNaturalProse(m.content).isNotEmpty);
    final int transcriptReserve =
        hasTranscript ? (limit * req.settings.effectiveTranscriptReserveRatio).round() : 0;
    final int optionalCeiling = math.max(used, limit - transcriptReserve);
    final Map<String, int> categoryCaps = <String, int>{
      if (req.settings.memoryBudgetRatio > 0)
        'memory': (limit * req.settings.memoryBudgetRatio).round(),
      if (req.settings.loreBudgetRatio > 0) 'lore': (limit * req.settings.loreBudgetRatio).round(),
      if (req.settings.pluginBudgetRatio > 0)
        'plugin': (limit * req.settings.pluginBudgetRatio).round(),
    };
    final Map<String, int> categoryUsed = <String, int>{};

    final int stateLeafCount =
        groupState(req.state).fold<int>(0, (int sum, StateGroup g) => sum + g.leaves.length);
    if (stateLeafCount > 60) {
      warnings.add(
          'state snapshot truncated to 60/$stateLeafCount leaves (priority: scene, speaker, inventory)');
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
      final int effectiveCeiling = b.required ? limit : math.min(ceiling, used + groupRoom);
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
      final String text = cleanNaturalProse(m.content);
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
        final String olderText = cleanNaturalProse(older.content);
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
        prefixHash:
            prefix.isEmpty ? '' : sha256.convert(utf8.encode(prefix)).toString().substring(0, 16),
        cacheableTokens: cacheableTokens,
        volatileTokens: math.max(0, totalTokens - cacheableTokens),
      ),
      stateRevision: req.state.revision,
      items: _legacyItems(messages, entries, inputText),
      macroSnapshot: macroState.toSnapshot(),
    );
  }

  List<CompiledPromptItem> _legacyItems(
    List<PromptMessage> messages,
    List<TraceEntry> entries,
    String inputText,
  ) {
    final List<CompiledPromptItem> out = <CompiledPromptItem>[];
    for (int i = 0; i < messages.length; i += 1) {
      final PromptMessage m = messages[i];
      final bool isPlayer =
          m.role == 'user' && inputText.isNotEmpty && m.content.contains(inputText);
      final String kind = isPlayer
          ? 'playerInput'
          : m.role == 'system'
              ? (i == 0 ? 'preset' : 'ooc')
              : 'history';
      out.add(CompiledPromptItem(
        identifier: 'legacy.$i',
        label: isPlayer ? 'playerInput' : (i == 0 ? 'staticPrefix' : '${m.role}#$i'),
        source: isPlayer ? 'player' : 'message.$i',
        kind: kind,
        role: m.role,
        text: m.content,
        tokens: _estimator.estimate(m.content),
        decision: BlockDecision.kept,
        name: m.name,
      ));
    }
    for (final TraceEntry e in entries) {
      if (e.decision != BlockDecision.dropped) continue;
      if ((e.originalTokens ?? 0) <= 0 && e.candidateKind != 'lore') continue;
      out.add(CompiledPromptItem(
        identifier: e.id ?? e.source,
        label: e.source,
        source: e.source,
        kind: e.section == ContextSection.lorebook
            ? 'lore'
            : (e.candidateKind == 'memory' || e.source.startsWith('mem.'))
                ? 'memory'
                : (e.candidateKind == 'plugin' ? 'plugin' : 'preset'),
        role: e.section.isSystem ? 'system' : 'assistant',
        text: e.note ?? '',
        tokens: 0,
        originalTokens: e.originalTokens,
        decision: BlockDecision.dropped,
        reason: e.reason ?? e.note,
        messageId: e.messageId,
        seq: e.seq,
      ));
    }
    return out;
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

  MacroContext _macroContext(CompileRequest req,
      {required bool withTime, MacroRuntimeState? state}) {
    final Character? speaker = req.activeSpeaker;
    String charName = speaker?.name.trim() ?? '';
    if (charName.isEmpty && req.primaryCard != null) {
      charName = req.primaryCard!.name.trim();
    }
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
      weekday: now == null
          ? null
          : <String>[
              'Monday',
              'Tuesday',
              'Wednesday',
              'Thursday',
              'Friday',
              'Saturday',
              'Sunday'
            ][now.weekday - 1],
      seed: req.macroSeed,
      now: now,
      state: state,
      isGroup: req.isGroupChat,
      explicitSpeaker: req.activeSpeaker != null,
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
      final String pluginTag =
          pluginId.isEmpty ? '' : (pluginSource.isEmpty ? pluginId : '$pluginId:$pluginSource');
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
  LoreScanResult _scanLore(CompileRequest req) {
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
    return scanLore(
      entries: req.lore,
      recent: req.transcript,
      playerInput: req.playerInput,
      scanDepth: req.settings.lorebookScanDepth,
      seedSeq: _seedSeq(req),
      extraText: extra.toString(),
      ignoreProbabilityIds: req.loreIgnoreProbabilityIds,
      ignoreAllProbability: req.loreIgnoreAllProbability,
    );
  }

  List<ContextBlock> _loreBlocks(CompileRequest req, MacroContext ctx, List<String> warnings) {
    if (req.lore.isEmpty) return const <ContextBlock>[];
    final LoreScanResult scan = _scanLore(req);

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
          role: e.injectionRole,
          injectionOrder: e.insertionOrder,
          protectedBlock: e.budgetProtected,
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
      final String statusTag =
          m.needsConfirmation ? (m.status == MemoryStatus.pending ? '【待确认】' : '【存在冲突版本】') : '';
      final String seq =
          withSeq && m.fromSeq != null ? '（seq ${m.fromSeq}-${m.toSeq ?? m.fromSeq}）' : '';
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
    b.writeln(
        '3. 保持 ${req.settings.narratorVoice == NarratorVoice.secondPerson ? '第二人称' : '第三人称'} 视角。');
    // Craft rules aimed at the recurring complaints about model RP prose:
    // metronome sentences, told-not-shown emotions, recycled imagery, and
    // endings that summarize instead of handing the beat back to the player.
    b.writeln('4. 句式长短交错，避免连续段落用同一种开头；用动作与细节呈现情绪，少用形容词直接断言情绪。');
    b.writeln('5. 不重复最近几回合出现过的意象、比喻与措辞；玩家已知的事实不要再复述。');
    b.writeln('6. 结尾停在一个可回应的动作、话语或悬念上，把下一步留给玩家；不要总结或预告后续剧情。');
    int n = 7;
    b.writeln('$n. 角色一致性优先：姓名、别名、身份、外貌、关系、目标、禁区与口吻须与前文和档案一致，核心角色不可被配角顶替；冲突时以世界规则、世界大纲和已提交状态为准。');
    n += 1;
    b.writeln(
        '$n. 信息权限：每个角色只知道其知识范围与亲眼所见，不得让配角全知；冲突时按「当前状态快照 > 正史/角色设定 > 场景与剧情摘要」的优先级判断，较新的已提交状态覆盖旧摘要。');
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
    final String state = _stateOnlyContract(req);
    final String cast = _castContract(req);
    return '$state${cast.isEmpty ? '' : '\n\n$cast'}';
  }

  String _stateOnlyContract(CompileRequest req) {
    final String examplePath =
        req.characters.isEmpty ? 'scene.weather' : 'characters.${req.characters.first.id}.mood';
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
若没有事实变化，不要输出代码块。''';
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
      b.writeln(
          '\n叙述者：${narrator.name}${narrator.persona.isEmpty ? '' : ' — ${narrator.persona}'}');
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
        return full ? CastDossier.full(c, withExamples: withExamples) : CastDossier.compact(c);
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

  // ---------------------------------------------------------- structured path

  static const Set<String> _kMarkerIds = <String>{
    'worldInfoBefore',
    'charDescription',
    'charPersonality',
    'scenario',
    'worldInfoAfter',
    'dialogueExamples',
    'mesExamples',
    'personaDescription',
    'chatHistory',
  };

  static const List<String> _kMissingCheckOrder = <String>[
    'worldInfoBefore',
    'charDescription',
    'charPersonality',
    'scenario',
    'worldInfoAfter',
    'dialogueExamples',
    'personaDescription',
    'chatHistory',
  ];

  static const List<String> _kContentMarkerOrder = <String>[
    'worldInfoBefore',
    'charDescription',
    'charPersonality',
    'scenario',
    'worldInfoAfter',
    'dialogueExamples',
    'personaDescription',
  ];

  static bool _isChatMarkerBlock(PresetPromptBlock b) =>
      b.identifier == 'chatHistory' || b.markerKey == 'chatHistory';

  static bool _isMarkerBlock(PresetPromptBlock b) =>
      b.isMarker || _isChatMarkerBlock(b) || _kMarkerIds.contains(b.identifier);

  static String _markerKeyOf(PresetPromptBlock b) {
    if (_isChatMarkerBlock(b)) return 'chatHistory';
    final String k = b.marker.isNotEmpty ? b.marker : b.identifier;
    if (k == 'mesExamples') return 'dialogueExamples';
    return k;
  }

  static String _validRole(String? role) {
    final String r = (role ?? '').trim().toLowerCase();
    if (r == 'system' || r == 'user' || r == 'assistant') return r;
    return 'system';
  }

  static String _resolveRole(String? primary, String? fallback) {
    if (primary != null && primary.trim().isNotEmpty) return _validRole(primary);
    return _validRole(fallback);
  }

  static PresetPromptPlan _defaultTavernPlan() {
    const List<String> markers = <String>[
      'worldInfoBefore',
      'charDescription',
      'charPersonality',
      'scenario',
      'worldInfoAfter',
      'dialogueExamples',
      'personaDescription',
      'chatHistory',
    ];
    final List<PresetPromptBlock> blocks = <PresetPromptBlock>[
      const PresetPromptBlock(
        identifier: 'main',
        name: 'Main Prompt',
        content: 'You are a roleplay narrator. Continue the story naturally.',
      ),
      for (final String m in markers)
        PresetPromptBlock(
          identifier: m,
          name: m,
          isMarker: true,
          marker: m,
        ),
      const PresetPromptBlock(
        identifier: 'jailbreak',
        name: 'Post-History Instructions',
        content: '',
      ),
    ];
    return PresetPromptPlan(
      blocks: blocks,
      promptOrder: <String>[for (final PresetPromptBlock b in blocks) b.identifier],
    );
  }

  /// Structured `prompt_order` + marker anchor + chat-depth assembly.
  ///
  /// Fixed fallback rules (documented so placement is predictable):
  /// - Missing `worldInfoBefore` / `chatHistory` are always reported in
  ///   `missingMarkers`; the other standard content markers are reported when
  ///   absent and their content is non-empty.
  /// - `worldRules` sits after `worldInfoBefore` lore (or right after `main`
  ///   when `worldInfoBefore` is absent). `stateSnapshot` / `stateDynamic` sit
  ///   right after `scenario`; memories sit right after `worldInfoAfter`.
  /// - Content of missing markers is emitted in built-in marker order in a
  ///   fallback prefix band immediately before `chatHistory` (never duplicated).
  /// - When `chatHistory` is absent, the chat sequence is placed after inline
  ///   prefix blocks and immediately before the first `jailbreak` block (or at
  ///   the end of `plan.blocks` inline items when there is no `jailbreak`).
  /// - Chat history is not merged: kept/trimmed transcript messages are emitted
  ///   one by one, with the newest player input as the last base chat message.
  ///   Depth items anchor into that complete base chat sequence at
  ///   `max(0, chatLen - depth)` (clamped to 0 = chat front when depth exceeds
  ///   history length), ordered by ascending `injectionOrder` at equal depth.
  CompiledPrompt _compileStructured(CompileRequest req, [MacroRuntimeState? sharedMacroState]) {
    final StorySettings s = req.settings;
    final int budget = s.maxContextTokens;
    final int reserved = s.reservedOutputTokens;
    final int limit = math.max(200, budget - reserved);
    final bool isAster = s.promptMode == PromptMode.asterEnhanced;
    final PresetPromptPlan plan = req.presetPlan ?? _defaultTavernPlan();
    final CharacterPromptFields? card = req.primaryCard;

    final List<String> warnings = <String>[];
    final List<TraceEntry> entries = <TraceEntry>[];
    final MacroRuntimeState macroState = sharedMacroState ??
        MacroRuntimeState(
          initialVariables: req.branchVariables,
          seed: req.macroSeed,
          now: req.now ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        );
    final MacroContext prefixCtx = _macroContext(req, withTime: false, state: macroState);
    final MacroContext tailCtx = _macroContext(req, withTime: true, state: macroState);

    String cleanMacro(String raw, MacroContext ctx, [String blockLabel = '']) =>
        applyMacrosDetailed(raw, ctx, block: blockLabel).text.trim();

    // Prompt regex rules run ONLY on compile copies (never DB content).
    const RegexPipeline regexPipeline = RegexPipeline();
    final Map<String, String> regexMacroMap = <String, String>{
      'char': prefixCtx.char,
      'user': prefixCtx.user,
      'world': prefixCtx.world,
      'persona': prefixCtx.persona,
    };
    final List<RegexRule> explicitPromptRegex = req.promptRegexRules
        .where((RegexRule r) =>
            r.enabled &&
            r.isExecutable &&
            r.placement.trim().isNotEmpty &&
            r.executionStage == RegexStage.prompt)
        .toList(growable: false);
    final List<RegexRule> legacyOutputRegex = req.promptRegexRules
        .where((RegexRule r) =>
            r.enabled &&
            r.isExecutable &&
            r.placement.trim().isEmpty &&
            r.stage == RegexStage.output &&
            !r.promptOnly)
        .toList(growable: false);
    ({String text, int hits, int ruleCount}) applyPromptRegex(String input, int depth,
        {bool isEdited = false}) {
      String cur = input;
      int hits = 0;
      final Set<String> hitIds = <String>{};
      for (final (List<RegexRule> list, RegexStage stage) in <(List<RegexRule>, RegexStage)>[
        (explicitPromptRegex, RegexStage.prompt),
        (legacyOutputRegex, RegexStage.output),
      ]) {
        if (list.isEmpty) continue;
        final List<RegexRule> filtered =
            isEdited ? list.where((RegexRule r) => r.runOnEdit).toList(growable: false) : list;
        if (filtered.isEmpty) continue;
        final RegexApplication res = regexPipeline.apply(
          filtered,
          cur,
          stage,
          storyId: req.story.id,
          depth: depth,
          macroValues: regexMacroMap,
        );
        cur = res.text;
        for (final RegexHit h in res.hits) {
          hits += h.count;
          hitIds.add(h.ruleId);
        }
        for (final MapEntry<String, String> f in res.failures.entries) {
          if (res.timedOutIds.contains(f.key)) {
            final String msg = '正则超时已跳过 (${f.key})';
            if (!warnings.contains(msg)) warnings.add(msg);
          }
        }
      }
      return (text: cur, hits: hits, ruleCount: hitIds.length);
    }

    final Map<_StructuredCandidate, ({String before, int hits, int rules})> regexMeta =
        <_StructuredCandidate, ({String before, int hits, int rules})>{};
    final Map<_StructuredCandidate, String> loreIdByCandidate = <_StructuredCandidate, String>{};
    final Map<_StructuredCandidate, String> detailByCandidate = <_StructuredCandidate, String>{};

    final String inputMacroText = cleanMacro(req.playerInput, tailCtx, 'playerInput');
    final ({String text, int hits, int ruleCount}) inputRegexResult =
        applyPromptRegex(inputMacroText, 0);
    final String inputText = inputRegexResult.text;
    final String noteText = cleanMacro(req.directorNote ?? '', tailCtx, 'directorNote');
    final String oocText = noteText.isEmpty ? '' : '【OOC】$noteText';

    int seqCounter = 0;
    final List<_StructuredCandidate> allCandidates = <_StructuredCandidate>[];

    _StructuredCandidate make({
      required String identifier,
      required String label,
      required String source,
      required String kind,
      required String role,
      required String text,
      required ContextSection section,
      required int budgetPriority,
      String? name,
      String? messageId,
      int? seq,
      bool protectedBlock = false,
      String? budgetGroup,
      String? pluginId,
      String? candidateKind,
      bool atDepth = false,
      int? depth,
      int? injectionOrder,
      String? compactText,
      bool trimOnBudget = false,
      String? traceNote,
      BlockDecision? preDecision,
      String? preReason,
      bool temporarilyDisabled = false,
      String? rawText,
      String? markerSlotKey,
      String? loreEntryId,
    }) {
      final _StructuredCandidate c = _StructuredCandidate(
        identifier: identifier,
        label: label,
        source: source,
        kind: kind,
        role: role,
        text: text,
        section: section,
        budgetPriority: budgetPriority,
        seqId: seqCounter++,
        name: name,
        messageId: messageId,
        seq: seq,
        protectedBlock: protectedBlock,
        budgetGroup: budgetGroup,
        pluginId: pluginId,
        candidateKind: candidateKind,
        atDepth: atDepth,
        depth: depth,
        injectionOrder: injectionOrder,
        compactText: compactText,
        trimOnBudget: trimOnBudget,
        traceNote: traceNote,
        preDecision: preDecision,
        preReason: preReason,
        temporarilyDisabled: temporarilyDisabled,
        rawText: rawText,
        markerSlotKey: markerSlotKey,
      );
      allCandidates.add(c);
      if (loreEntryId != null) loreIdByCandidate[c] = loreEntryId;
      return c;
    }

    // Lore scan + scan-skip diagnostics (trace only, so skipped keywords do not
    // flood the prompt structure panel).
    final LoreScanResult loreScan = _scanLore(req);
    for (final LoreSkip skip in loreScan.skipped) {
      if (skip.reason == 'probability_miss') {
        warnings.add('lore "${skip.title}" was rolled out (probability)');
      }
      entries.add(TraceEntry(
        section: ContextSection.lorebook,
        source: 'lore.scan:${skip.title}',
        decision: BlockDecision.dropped,
        tokens: 0,
        originalTokens: 0,
        note: skip.reason,
        reason: skip.reason,
        candidateKind: 'lore',
      ));
      LoreEntry? sourceEntry;
      for (final LoreEntry e in req.lore) {
        if (e.id == skip.id) {
          sourceEntry = e;
          break;
        }
      }
      final _StructuredCandidate skipCandidate = make(
        identifier: 'lore.${skip.id}',
        label: skip.title,
        source: 'lore.scan:${skip.title}',
        kind: 'lore',
        role: _validRole(sourceEntry?.injectionRole ?? 'system'),
        text: '',
        rawText: sourceEntry?.content ?? '',
        section: ContextSection.lorebook,
        budgetPriority: 99,
        preDecision: BlockDecision.dropped,
        preReason: skip.reason,
        candidateKind: 'lore',
        loreEntryId: skip.id,
        traceNote: skip.reason,
      );
      if (skip.roll != null || skip.probability != null) {
        detailByCandidate[skipCandidate] =
            'roll=${skip.roll ?? '—'} / threshold=${skip.probability ?? '—'}';
      }
    }

    // Marker presence / first marker metadata / disabled marker slots.
    final Map<String, PresetPromptBlock> firstMarkerByKey = <String, PresetPromptBlock>{};
    final Set<String> presentKeys = <String>{};
    final Set<String> disabledMarkerKeys = <String>{};
    for (final PresetPromptBlock b in plan.blocks) {
      if (!_isMarkerBlock(b)) continue;
      final String key = _markerKeyOf(b);
      presentKeys.add(key);
      firstMarkerByKey.putIfAbsent(key, () => b);
      final bool markerOff = !b.enabled || req.disabledPresetBlockIds.contains(b.identifier);
      if (markerOff && key != 'chatHistory') disabledMarkerKeys.add(key);
    }
    final bool hasChatMarker = presentKeys.contains('chatHistory');

    String markerRole(String key) => _validRole(firstMarkerByKey[key]?.role ?? 'system');
    String markerLabel(String key) {
      final String? name = firstMarkerByKey[key]?.name;
      return name == null || name.trim().isEmpty ? key : name;
    }

    List<_StructuredCandidate> buildLore(
      List<LoreEntry> list, {
      required MacroContext ctx,
      bool atDepth = false,
      int? fixedDepth,
      int? fixedOrder,
      String? slotKey,
    }) {
      final List<_StructuredCandidate> out = <_StructuredCandidate>[];
      for (final LoreEntry e in list) {
        final int? d = atDepth ? (fixedDepth ?? (e.depth < 0 ? 0 : e.depth)) : null;
        String loreBody = e.content;
        if (req.loreRegexRules.isNotEmpty) {
          final List<RegexRule> worldRules = req.loreRegexRules
              .where((RegexRule r) => r.enabled && r.isExecutable)
              .toList(growable: false);
          if (worldRules.isNotEmpty) {
            loreBody = regexPipeline
                .apply(worldRules, loreBody, RegexStage.worldInfo,
                    storyId: req.story.id, depth: d ?? 0, macroValues: regexMacroMap)
                .text;
          }
        }
        final String text = cleanMacro('[${e.title}]\n$loreBody', ctx, 'lore:${e.title}');
        out.add(make(
          identifier: e.id.trim().isEmpty ? 'lore.${e.title}' : 'lore.${e.id}',
          label: e.title,
          source: 'lore:${e.title}',
          kind: 'lore',
          role: _validRole(e.injectionRole),
          text: text,
          section: ContextSection.lorebook,
          budgetPriority: (e.constant || e.budgetProtected) ? 8 : 50 - e.priority.clamp(0, 10),
          // P-05: constant and budget_protected lore never fall under the hard
          // 20% lore cap; loreBudgetRatio is only a soft target for other lore.
          protectedBlock: e.budgetProtected || e.constant,
          budgetGroup: 'lore',
          loreEntryId: e.id,
          candidateKind: 'lore',
          atDepth: d != null,
          depth: d,
          injectionOrder: fixedOrder ?? e.insertionOrder,
          traceNote: e.constant ? 'constant lore' : null,
          preDecision: text.isEmpty ? BlockDecision.dropped : null,
          preReason: text.isEmpty ? 'empty' : null,
          markerSlotKey: slotKey,
        ));
      }
      return out;
    }

    final String cardDesc = cleanMacro(card?.description ?? '', prefixCtx);
    final String cardPers = cleanMacro(card?.personality ?? '', prefixCtx);
    final String cardScenarioOnly = cleanMacro(card?.scenario ?? '', prefixCtx);
    final List<String> worldScenarioParts = <String>[
      if (req.world.premise.trim().isNotEmpty) cleanMacro(req.world.premise, prefixCtx),
      if (req.world.setting.trim().isNotEmpty) cleanMacro(req.world.setting, prefixCtx),
    ]..removeWhere((String e) => e.isEmpty);
    final String worldScenario = worldScenarioParts.join('\n\n');
    final String scenarioText = <String>[
      if (cardScenarioOnly.isNotEmpty) cardScenarioOnly,
      if (worldScenario.isNotEmpty) worldScenario,
    ].join('\n\n');
    final String cardMes = cleanMacro(card?.mesExample ?? '', prefixCtx);
    final String personaDesc = cleanMacro(req.persona?.description ?? '', prefixCtx);
    final String cardSys = cleanMacro(card?.systemPrompt ?? '', prefixCtx);
    final String cardPostHist = cleanMacro(card?.postHistoryInstructions ?? '', tailCtx);
    final String cardDepth = cleanMacro(card?.depthPrompt ?? '', tailCtx);
    final String worldRulesText = cleanMacro(req.world.rules, prefixCtx);

    // Marker content groups.
    final Map<String, List<_StructuredCandidate>> groups = <String, List<_StructuredCandidate>>{};
    groups['worldInfoBefore'] = buildLore(
      loreScan.beforeChar,
      ctx: prefixCtx,
      slotKey: 'worldInfoBefore',
    );
    groups['charDescription'] = <_StructuredCandidate>[
      if (cardDesc.isNotEmpty)
        make(
          identifier: 'charDescription',
          label: markerLabel('charDescription'),
          source: 'card.description',
          kind: 'character',
          role: markerRole('charDescription'),
          text: cardDesc,
          section: ContextSection.worldFacts,
          budgetPriority: 20,
          markerSlotKey: 'charDescription',
        ),
    ];
    groups['charPersonality'] = <_StructuredCandidate>[
      if (cardPers.isNotEmpty)
        make(
          identifier: 'charPersonality',
          label: markerLabel('charPersonality'),
          source: 'card.personality',
          kind: 'character',
          role: markerRole('charPersonality'),
          text: cardPers,
          section: ContextSection.worldFacts,
          budgetPriority: 5,
          protectedBlock: true,
          markerSlotKey: 'charPersonality',
        ),
    ];
    groups['scenario'] = <_StructuredCandidate>[
      if (scenarioText.isNotEmpty)
        make(
          identifier: 'scenario',
          label: markerLabel('scenario'),
          source: 'scenario',
          kind: 'world',
          role: markerRole('scenario'),
          text: scenarioText,
          section: ContextSection.worldFacts,
          budgetPriority: 22,
          traceNote: 'scenario 固定规则：角色卡 scenario 在前，世界 premise/setting 补充在后',
          markerSlotKey: 'scenario',
        ),
    ];
    groups['worldInfoAfter'] = buildLore(
      loreScan.afterChar,
      ctx: prefixCtx,
      slotKey: 'worldInfoAfter',
    );
    groups['dialogueExamples'] = _buildDialogueExampleCandidates(
      rawMesExample: card?.mesExample ?? '',
      ctx: prefixCtx,
      cleanMacro: cleanMacro,
      req: req,
      make: make,
      label: markerLabel('dialogueExamples'),
      role: markerRole('dialogueExamples'),
    );
    groups['personaDescription'] = <_StructuredCandidate>[
      if (personaDesc.isNotEmpty)
        make(
          identifier: 'personaDescription',
          label: markerLabel('personaDescription'),
          source: 'persona.description',
          kind: 'character',
          role: markerRole('personaDescription'),
          text: personaDesc,
          section: ContextSection.worldFacts,
          budgetPriority: 23,
          markerSlotKey: 'personaDescription',
        ),
    ];

    // Explicit after-main group: card system prompt (merge mode) is immediately
    // adjacent to main; optional Aster guardrails / style guide follow it.
    final bool replaceMainMode = s.cardSystemPromptMode == 'replaceMain' && cardSys.isNotEmpty;
    final List<_StructuredCandidate> afterMainList = <_StructuredCandidate>[];
    if (cardSys.isNotEmpty && !replaceMainMode) {
      afterMainList.add(make(
        identifier: 'cardSystemPrompt',
        label: 'cardSystemPrompt',
        source: 'card.systemPrompt',
        kind: 'character',
        role: 'system',
        text: cardSys,
        section: ContextSection.guardrails,
        budgetPriority: 5,
        protectedBlock: true,
        traceNote: 'cardSystemPromptMode=${s.cardSystemPromptMode}',
      ));
    }
    // Opt-in author notes (already filtered by session flag): named optional
    // slot right after cardSystemPrompt, never on by default.
    final String cardCreatorNotes = cleanMacro(card?.creatorNotes ?? '', tailCtx, 'creatorNotes');
    if (cardCreatorNotes.isNotEmpty) {
      afterMainList.add(make(
        identifier: 'creatorNotes',
        label: 'creator_notes',
        source: 'card.creatorNotes',
        kind: 'character',
        role: 'system',
        text: cardCreatorNotes,
        section: ContextSection.character,
        budgetPriority: 40,
        traceNote: 'opt-in creator_notes injection',
      ));
    }
    if (isAster) {
      afterMainList.add(make(
        identifier: 'aster_guardrails',
        label: 'guardrails',
        source: 'aster.guardrails',
        kind: 'aster',
        role: 'system',
        text: cleanMacro(_guardrails(req), prefixCtx),
        section: ContextSection.guardrails,
        budgetPriority: 18,
        traceNote: 'Aster enhanced guardrails (optional, non-required)',
      ));
      if (req.style != null) {
        final String styleText = cleanMacro(_styleGuide(req.style!), prefixCtx);
        if (styleText.isNotEmpty) {
          afterMainList.add(make(
            identifier: 'styleGuide',
            label: 'styleGuide',
            source: 'style',
            kind: 'style',
            role: 'system',
            text: styleText,
            section: ContextSection.styleGuide,
            budgetPriority: 24,
            traceNote: 'Aster style guide (optional, non-required)',
          ));
        }
      }
    }
    final _StructuredCandidate? worldRulesCandidate = worldRulesText.isEmpty
        ? null
        : make(
            identifier: 'worldRules',
            label: 'worldRules',
            source: 'worldRules',
            kind: 'world',
            role: 'system',
            text: worldRulesText,
            section: ContextSection.worldFacts,
            budgetPriority: 26,
            traceNote: 'worldRules optional slot (after worldInfoBefore)',
          );
    if (worldRulesCandidate != null) {
      if (presentKeys.contains('worldInfoBefore')) {
        groups['worldInfoBefore']!.add(worldRulesCandidate);
      } else {
        afterMainList.add(worldRulesCandidate);
      }
    }
    groups['afterMainGroup'] = afterMainList;

    final String stateSnapText = cleanMacro(_stateSnapshot(req), prefixCtx);
    final String dynStateText = cleanMacro(_dynamicSpeakerState(req), prefixCtx);
    groups['stateExtras'] = <_StructuredCandidate>[
      if (stateSnapText.isNotEmpty)
        make(
          identifier: 'stateSnapshot',
          label: 'stateSnapshot',
          source: 'state',
          kind: 'state',
          role: 'system',
          text: stateSnapText,
          section: ContextSection.stateSnapshot,
          budgetPriority: 42,
          traceNote: 'state snapshot optional slot after scenario',
        ),
      if (dynStateText.isNotEmpty)
        make(
          identifier: 'stateDynamic',
          label: 'stateDynamic',
          source: 'state.dynamic',
          kind: 'state',
          role: 'system',
          text: dynStateText,
          section: ContextSection.stateSnapshot,
          budgetPriority: 43,
        ),
    ];

    final List<_StructuredCandidate> afterWorldExtras = <_StructuredCandidate>[];
    if (isAster) {
      final String worldFactsText = cleanMacro(_worldFacts(req), prefixCtx);
      if (worldFactsText.isNotEmpty) {
        afterWorldExtras.add(make(
          identifier: 'worldFacts',
          label: 'worldFacts',
          source: 'world',
          kind: 'world',
          role: 'system',
          text: worldFactsText,
          section: ContextSection.worldFacts,
          budgetPriority: 38,
          traceNote: 'Aster world facts + cast dossier (optional)',
        ));
      }
      final String knowledgeText = cleanMacro(_knowledgeBlock(req), prefixCtx);
      if (knowledgeText.isNotEmpty) {
        afterWorldExtras.add(make(
          identifier: 'knowledge',
          label: 'knowledge',
          source: 'knowledge.${req.activeSpeaker?.name ?? 'narrator'}',
          kind: 'world',
          role: 'system',
          text: knowledgeText,
          section: ContextSection.worldFacts,
          budgetPriority: 36,
        ));
      }
      final String outlineText = cleanMacro(req.outlineDigest, prefixCtx);
      if (outlineText.isNotEmpty) {
        afterWorldExtras.add(make(
          identifier: 'outlineDigest',
          label: 'outlineDigest',
          source: 'outline',
          kind: 'outline',
          role: 'system',
          text: outlineText,
          section: ContextSection.narrative,
          budgetPriority: 41,
          trimOnBudget: true,
        ));
      }
      final String threadsText = cleanMacro(req.threadsDigest, prefixCtx);
      if (threadsText.isNotEmpty) {
        afterWorldExtras.add(make(
          identifier: 'threads',
          label: 'threads',
          source: 'threads',
          kind: 'memory',
          role: 'system',
          text: threadsText,
          section: ContextSection.narrative,
          budgetGroup: 'memory',
          budgetPriority: 44,
          trimOnBudget: true,
        ));
      }
    }
    // Memories already had macros applied inside `_memoryBlocks`; do not rescan.
    final List<ContextBlock> memBlocks = _memoryBlocks(req, prefixCtx);
    for (int i = 0; i < memBlocks.length; i += 1) {
      final ContextBlock mb = memBlocks[i];
      if (mb.diagnosticOnly) continue;
      final String text = mb.text.trim();
      afterWorldExtras.add(make(
        identifier: '${mb.source}#$i',
        label: mb.source,
        source: mb.source,
        kind: 'memory',
        role: 'system',
        text: text,
        section: ContextSection.narrative,
        budgetGroup: mb.budgetGroup ?? 'memory',
        candidateKind: 'memory',
        budgetPriority: 60,
        traceNote: mb.traceNote,
        preDecision: text.isEmpty ? BlockDecision.dropped : null,
        preReason: text.isEmpty ? 'empty' : null,
      ));
    }
    groups['afterWorldExtras'] = afterWorldExtras;

    // Apply marker-disabled suppression to mapped slot contents before budget.
    if (disabledMarkerKeys.isNotEmpty) {
      for (final List<_StructuredCandidate> list in groups.values) {
        for (final _StructuredCandidate c in list) {
          if (c.markerSlotKey != null && disabledMarkerKeys.contains(c.markerSlotKey)) {
            c.preDecision = BlockDecision.dropped;
            c.preReason = 'marker_disabled';
          }
        }
      }
    }

    // Depth injection pool (anchors into base chat sequence).
    final List<_StructuredCandidate> depthCandidates = <_StructuredCandidate>[];

    final String authorsNoteText = cleanMacro(plan.authorsNote, tailCtx);
    if (authorsNoteText.isNotEmpty) {
      depthCandidates.add(make(
        identifier: 'authors_note',
        label: 'authors_note',
        source: 'preset.authors_note',
        kind: 'authorNote',
        role: _validRole(plan.authorsNoteRole),
        text: authorsNoteText,
        section: ContextSection.narrative,
        budgetPriority: 25,
        atDepth: true,
        depth: plan.authorsNoteDepth < 0 ? 0 : plan.authorsNoteDepth,
        injectionOrder: 0,
        traceNote: 'preset authors_note depth injection',
      ));
    }
    if (cardPostHist.isNotEmpty) {
      depthCandidates.add(make(
        identifier: 'cardPostHistory',
        label: 'post_history_instructions',
        source: 'card.post_history_instructions',
        kind: 'character',
        role: _resolveRole(card?.postHistoryRole, s.authorNoteRole),
        text: cardPostHist,
        section: ContextSection.guardrails,
        budgetPriority: 5,
        protectedBlock: true,
        atDepth: true,
        depth: (card?.postHistoryDepth ?? s.authorNoteDepth) < 0
            ? 0
            : (card?.postHistoryDepth ?? s.authorNoteDepth),
        injectionOrder: 40,
        traceNote: 'card post_history_instructions (protected)',
      ));
    }
    if (cardDepth.isNotEmpty) {
      depthCandidates.add(make(
        identifier: 'cardDepthPrompt',
        label: 'depth_prompt',
        source: 'card.depth_prompt',
        kind: 'character',
        role: _resolveRole(card?.depthPromptRole, s.authorNoteRole),
        text: cardDepth,
        section: ContextSection.narrative,
        budgetPriority: 25,
        atDepth: true,
        depth: (card?.depthPromptDepth ?? s.authorNoteDepth) < 0
            ? 0
            : (card?.depthPromptDepth ?? s.authorNoteDepth),
        injectionOrder: 30,
        traceNote: 'card depth_prompt',
      ));
    }
    for (final int d in loreScan.depths) {
      depthCandidates.addAll(buildLore(
        loreScan.atDepth[d]!,
        ctx: tailCtx,
        atDepth: true,
        fixedDepth: d < 0 ? 0 : d,
      ));
    }
    // Fixed rule: before_authors_note lore lands just before authors_note and
    // after_authors_note lore just after authors_note at authorNoteDepth.
    depthCandidates.addAll(buildLore(
      loreScan.beforeNote,
      ctx: tailCtx,
      atDepth: true,
      fixedDepth: s.authorNoteDepth < 0 ? 0 : s.authorNoteDepth,
      fixedOrder: -10,
    ));
    depthCandidates.addAll(buildLore(
      loreScan.afterNote,
      ctx: tailCtx,
      atDepth: true,
      fixedDepth: s.authorNoteDepth < 0 ? 0 : s.authorNoteDepth,
      fixedOrder: 10,
    ));

    // Plugin notes as named, non-required, plugin-budgeted depth blocks.
    for (int i = 0; i < req.promptNotes.length; i += 1) {
      final PromptNote note = req.promptNotes[i];
      final String text = cleanMacro(note.text, tailCtx);
      if (text.isEmpty) continue;
      final String pluginSource = note.source.trim();
      final String noteKey = pluginSource.isEmpty ? '$i' : '$pluginSource.$i';
      final String source = 'note.$noteKey';
      final String pluginId = note.pluginId ?? '';
      final String pluginTag =
          pluginId.isEmpty ? '' : (pluginSource.isEmpty ? pluginId : '$pluginId:$pluginSource');
      depthCandidates.add(make(
        identifier: source,
        label: (note.pluginName?.trim().isNotEmpty ?? false)
            ? note.pluginName!.trim()
            : (pluginSource.isNotEmpty ? pluginSource : 'plugin'),
        source: source,
        kind: 'plugin',
        role: 'system',
        text: text,
        section: ContextSection.narrative,
        budgetGroup: 'plugin',
        candidateKind: 'plugin',
        pluginId: note.pluginId,
        budgetPriority: 55,
        atDepth: true,
        depth: s.authorNoteDepth < 0 ? 0 : s.authorNoteDepth,
        injectionOrder: 20 + note.order,
        traceNote: pluginTag.isEmpty ? null : 'plugin=$pluginTag',
      ));
    }

    // State / cast contracts: independent switches, never protected, compactable.
    final bool stateWritesOn = s.allowModelStateWrites && s.stateWriteMode != StateWriteMode.off;
    final int contractDepth = s.authorNoteDepth < 0 ? 0 : s.authorNoteDepth;
    final String contractRole = _validRole(s.authorNoteRole);
    final String stateFullText = cleanMacro(_stateOnlyContract(req), tailCtx);
    if (stateWritesOn) {
      depthCandidates.add(make(
        identifier: 'state_contract',
        label: 'state_contract',
        source: 'state.contract',
        kind: 'contract',
        role: contractRole,
        text: stateFullText,
        section: ContextSection.outputContract,
        budgetPriority: 80,
        atDepth: true,
        depth: contractDepth,
        injectionOrder: 100,
        compactText: cleanMacro(
          '若本回合改变世界事实，在正文后附 ```state {"ops":[...]}```（baseRevision ${req.state.revision}）。',
          tailCtx,
        ),
        traceNote: 'optional state contract (non-required, non-protected)',
      ));
    } else {
      depthCandidates.add(make(
        identifier: 'state_contract',
        label: 'state_contract',
        source: 'state.contract',
        kind: 'contract',
        role: contractRole,
        text: stateFullText,
        section: ContextSection.outputContract,
        budgetPriority: 80,
        atDepth: true,
        depth: contractDepth,
        injectionOrder: 100,
        preDecision: BlockDecision.dropped,
        preReason: 'state_off',
        traceNote: 'state writes disabled; contract not injected',
      ));
    }
    if (s.characterIntakeMode != CharacterIntakeMode.off) {
      final String castText = cleanMacro(_castContract(req), tailCtx);
      if (castText.isNotEmpty) {
        depthCandidates.add(make(
          identifier: 'cast_contract',
          label: 'cast_contract',
          source: 'cast.contract',
          kind: 'contract',
          role: contractRole,
          text: castText,
          section: ContextSection.outputContract,
          budgetPriority: 82,
          atDepth: true,
          depth: contractDepth,
          injectionOrder: 110,
          compactText: cleanMacro(
            '若剧情首次出现值得保留的新角色，在正文后附 ```cast {"create":[...]}```。',
            tailCtx,
          ),
          traceNote: 'optional cast contract (non-required, non-protected)',
        ));
      }
    }

    // Prompt-order inline candidates and preset atDepth candidates.
    final Map<int, List<_StructuredCandidate>> orderCandidates =
        <int, List<_StructuredCandidate>>{};
    final bool hasMainBlock = plan.blocks.any(
      (PresetPromptBlock b) => !_isMarkerBlock(b) && b.identifier == 'main',
    );
    final Set<String> warnedCustomMarkers = <String>{};

    for (int pIdx = 0; pIdx < plan.blocks.length; pIdx += 1) {
      final PresetPromptBlock b = plan.blocks[pIdx];
      if (_isMarkerBlock(b)) {
        final String key = _markerKeyOf(b);
        if (key != 'chatHistory' && !groups.containsKey(key)) {
          final String text = cleanMacro(b.content, prefixCtx);
          orderCandidates[pIdx] = <_StructuredCandidate>[
            make(
              identifier: b.identifier,
              label: b.name.isEmpty ? b.identifier : b.name,
              source: 'preset.${b.identifier}',
              kind: 'preset',
              role: _validRole(b.role),
              text: text,
              rawText: b.content,
              section: ContextSection.worldFacts,
              budgetPriority: 99,
              preDecision: BlockDecision.dropped,
              preReason: 'unhandled_marker',
              traceNote: 'unhandled custom marker ${b.markerKey}',
            ),
          ];
          if (warnedCustomMarkers.add(key)) {
            warnings.add('预设包含未识别的 marker「${b.markerKey}」，已忽略（不注入 marker 文本）');
          }
        }
        continue;
      }

      final bool afterChat = chatAfterPlanIndex(plan, pIdx);
      final String macroText = cleanMacro(b.content, afterChat ? tailCtx : prefixCtx);
      final String identifier = b.identifier;
      final String label = replaceMainMode && identifier == 'main'
          ? (b.name.isEmpty ? 'main' : b.name)
          : (b.name.isEmpty ? b.identifier : b.name);
      String text = macroText;
      String source = 'preset.${b.identifier}';
      String kind = 'preset';
      final String role = _validRole(b.role);
      bool protectedBlock = b.effectiveProtected;
      String traceNote = b.systemPrompt ? 'systemPrompt: true' : '';

      if (replaceMainMode && identifier == 'main') {
        text = cardSys;
        source = 'card.systemPrompt';
        kind = 'character';
        protectedBlock = b.effectiveProtected;
        traceNote = <String>[
          'replaceMain: card.systemPrompt replaces main text',
          if (b.systemPrompt) 'systemPrompt: true',
        ].join('; ');
      }

      BlockDecision? preDecision;
      String? preReason;
      String? rawText;
      if (!b.enabled) {
        preDecision = BlockDecision.dropped;
        preReason = 'disabled';
        rawText = b.content;
      } else if (text.trim().isEmpty) {
        preDecision = BlockDecision.dropped;
        preReason = 'empty';
      }

      final _StructuredCandidate c = make(
        identifier: identifier,
        label: label,
        source: source,
        kind: kind,
        role: role,
        text: text,
        rawText: rawText,
        section: identifier == 'main' || identifier == 'jailbreak'
            ? ContextSection.guardrails
            : ContextSection.worldFacts,
        budgetPriority: 15,
        protectedBlock: protectedBlock,
        atDepth: b.atDepth,
        depth: b.atDepth ? (b.depth < 0 ? 0 : b.depth) : null,
        injectionOrder: b.injectionOrder,
        traceNote: traceNote.isEmpty ? null : traceNote,
        preDecision: preDecision,
        preReason: preReason,
      );
      if (b.atDepth && preDecision == null) {
        depthCandidates.add(c);
      } else {
        // Disabled / empty atDepth blocks still show at their prompt_order row.
        orderCandidates[pIdx] = <_StructuredCandidate>[c];
      }
    }

    // Missing marker diagnostics.
    final Set<String> missingSet = <String>{};
    if (!presentKeys.contains('worldInfoBefore')) missingSet.add('worldInfoBefore');
    if (!hasChatMarker) missingSet.add('chatHistory');
    if (!presentKeys.contains('charDescription') && cardDesc.isNotEmpty) {
      missingSet.add('charDescription');
    }
    if (!presentKeys.contains('charPersonality') && cardPers.isNotEmpty) {
      missingSet.add('charPersonality');
    }
    if (!presentKeys.contains('scenario') && scenarioText.isNotEmpty) {
      missingSet.add('scenario');
    }
    if (!presentKeys.contains('worldInfoAfter') && loreScan.afterChar.isNotEmpty) {
      missingSet.add('worldInfoAfter');
    }
    if (!presentKeys.contains('dialogueExamples') && cardMes.isNotEmpty) {
      missingSet.add('dialogueExamples');
    }
    if (!presentKeys.contains('personaDescription') && personaDesc.isNotEmpty) {
      missingSet.add('personaDescription');
    }
    final List<String> missingMarkers = <String>[
      for (final String k in _kMissingCheckOrder)
        if (missingSet.contains(k)) k,
    ];
    for (final String m in missingMarkers) {
      warnings.add('预设缺少 $m marker，已按默认位置放置');
    }

    int? chatFallbackIdx;
    if (!hasChatMarker) {
      for (int i = 0; i < plan.blocks.length; i += 1) {
        final PresetPromptBlock b = plan.blocks[i];
        if (!_isMarkerBlock(b) && b.identifier == 'jailbreak') {
          chatFallbackIdx = i;
          break;
        }
      }
    }

    // Prefill aggregation & policy.
    final List<String> prefillParts = <String>[];
    for (final PresetPromptBlock b in plan.blocks) {
      if (_isMarkerBlock(b)) continue;
      if (!b.enabled) continue;
      if (req.disabledPresetBlockIds.contains(b.identifier) ||
          req.disabledBlockSources.contains('preset.${b.identifier}') ||
          req.disabledBlockSources.contains(b.identifier)) {
        continue;
      }
      final String p = cleanMacro(b.prefill, tailCtx);
      if (p.isNotEmpty) prefillParts.add(p);
    }
    final String topPrefill = cleanMacro(plan.prefill, tailCtx);
    if (topPrefill.isNotEmpty) prefillParts.add(topPrefill);
    final String effectivePrefill = prefillParts.where((String p) => p.isNotEmpty).join('\n');

    final String policy = s.prefillPolicy.trim();
    final bool policyOff = policy == 'off' || policy == 'none' || policy == 'disable';
    final bool policyNativeOnly = policy == 'nativeOnly' || policy == 'keepRaw';
    bool prefillActive = false;
    bool prefillMapped = false;
    String prefillText = '';
    _StructuredCandidate? prefillCandidate;

    if (policyOff) {
      if (effectivePrefill.isNotEmpty) {
        prefillCandidate = make(
          identifier: 'prefill',
          label: 'prefill',
          source: 'preset.prefill',
          kind: 'prefill',
          role: 'assistant',
          text: effectivePrefill,
          section: ContextSection.prefill,
          budgetPriority: 1,
          preDecision: BlockDecision.dropped,
          preReason: 'prefill_policy_off',
          traceNote: 'prefill disabled by prefillPolicy=$policy',
        );
      }
    } else if (policyNativeOnly) {
      if (req.providerNativePrefill) {
        if (effectivePrefill.isNotEmpty) {
          prefillActive = true;
          prefillText = effectivePrefill;
          prefillMapped = false;
          prefillCandidate = make(
            identifier: 'prefill',
            label: 'prefill',
            source: 'preset.prefill',
            kind: 'prefill',
            role: 'assistant',
            text: effectivePrefill,
            section: ContextSection.prefill,
            budgetPriority: 1,
            traceNote: 'prefill native assistant',
          );
        }
      } else {
        prefillCandidate = make(
          identifier: 'prefill',
          label: 'prefill',
          source: 'preset.prefill',
          kind: 'prefill',
          role: 'assistant',
          text: effectivePrefill,
          section: ContextSection.prefill,
          budgetPriority: 1,
          preDecision: BlockDecision.dropped,
          preReason: 'prefill_not_supported',
          traceNote: 'provider does not support native prefill',
        );
      }
    } else {
      if (effectivePrefill.isNotEmpty) {
        prefillActive = true;
        prefillText = effectivePrefill;
        prefillMapped = !req.providerNativePrefill;
        prefillCandidate = make(
          identifier: 'prefill',
          label: 'prefill',
          source: 'preset.prefill',
          kind: 'prefill',
          role: 'assistant',
          text: effectivePrefill,
          section: ContextSection.prefill,
          budgetPriority: 1,
          traceNote: prefillMapped ? 'prefill_compat_mapped' : 'prefill native assistant',
        );
        if (prefillMapped) {
          warnings.add('prefill 兼容映射：已映射为末尾 assistant 消息');
        }
      }
    }

    // Special reserved candidates.
    final _StructuredCandidate? playerCandidate = inputText.isNotEmpty
        ? make(
            identifier: 'playerInput',
            label: 'playerInput',
            source: 'player',
            kind: 'playerInput',
            role: 'user',
            text: inputText,
            section: ContextSection.playerInput,
            budgetPriority: 0,
            name: _userName(req),
          )
        : null;
    if (playerCandidate != null && (inputRegexResult.hits > 0 || inputText != inputMacroText)) {
      regexMeta[playerCandidate] = (
        before: inputMacroText,
        hits: inputRegexResult.hits,
        rules: inputRegexResult.ruleCount,
      );
    }
    final _StructuredCandidate? directorCandidate = oocText.isNotEmpty
        ? make(
            identifier: 'directorNote',
            label: 'directorNote',
            source: 'director',
            kind: 'ooc',
            role: 'system',
            text: oocText,
            section: ContextSection.ooc,
            budgetPriority: 1,
            traceNote: 'one-off direction, kept out of the transcript',
          )
        : null;

    final List<_StructuredCandidate> transcriptCandidates = <_StructuredCandidate>[];
    final List<Message> cleanTranscript = <Message>[
      for (final Message m in req.transcript)
        if (m.includeInPrompt && !m.deleted && cleanNaturalProse(m.content).isNotEmpty) m,
    ];
    final int chatLenForDepth = cleanTranscript.length + (inputText.isNotEmpty ? 1 : 0);
    for (int ti = 0; ti < cleanTranscript.length; ti += 1) {
      final Message m = cleanTranscript[ti];
      final String clean = cleanNaturalProse(m.content);
      final int logicalDepth = chatLenForDepth - 1 - ti;
      final ({String text, int hits, int ruleCount}) rRes =
          applyPromptRegex(clean, logicalDepth, isEdited: m.edited);
      final _Piece piece = _Piece.of(m, req, rRes.text);
      final _StructuredCandidate tc = make(
        identifier: m.id.isNotEmpty ? m.id : 'msg.${m.seq}',
        label: '#${m.seq}',
        source: 'msg.${m.seq}',
        kind: 'history',
        role: piece.role,
        text: rRes.text,
        section: ContextSection.transcript,
        budgetPriority: 50,
        name: piece.name,
        messageId: m.id,
        seq: m.seq,
        traceNote: rRes.ruleCount > 0 ? 'prompt_regex_rules=${rRes.ruleCount}' : null,
      );
      if (rRes.hits > 0 || rRes.text != clean) {
        regexMeta[tc] = (before: clean, hits: rRes.hits, rules: rRes.ruleCount);
      }
      transcriptCandidates.add(tc);
    }

    final List<_StructuredCandidate> unlistedCandidates = <_StructuredCandidate>[
      for (final PresetPromptBlock b in plan.unlistedBlocks)
        make(
          identifier: b.identifier,
          label: b.name.isEmpty ? b.identifier : b.name,
          source: 'preset.${b.identifier}',
          kind: 'preset',
          role: _validRole(b.role),
          text: cleanMacro(b.content, prefixCtx),
          rawText: b.content,
          section: ContextSection.narrative,
          budgetPriority: 99,
          protectedBlock: b.effectiveProtected,
          injectionOrder: b.injectionOrder,
          preDecision: BlockDecision.dropped,
          preReason: 'not_in_prompt_order',
          traceNote: 'not in prompt_order',
        ),
    ];

    _StructuredCandidate? cardSysStartCandidate;
    if (!hasMainBlock && cardSys.isNotEmpty && replaceMainMode) {
      cardSysStartCandidate = make(
        identifier: 'cardSystemPrompt',
        label: 'cardSystemPrompt',
        source: 'card.systemPrompt',
        kind: 'character',
        role: 'system',
        text: cardSys,
        section: ContextSection.guardrails,
        budgetPriority: 5,
        protectedBlock: true,
        traceNote: 'replaceMain: no main block, prepended',
      );
    }

    final Set<_StructuredCandidate> nonOptional = <_StructuredCandidate>{
      if (playerCandidate != null) playerCandidate,
      if (directorCandidate != null) directorCandidate,
      if (prefillCandidate != null) prefillCandidate,
      ...transcriptCandidates,
    };

    bool isTempDisabled(_StructuredCandidate c) {
      if (c.section == ContextSection.playerInput ||
          c.section == ContextSection.transcript ||
          c.section == ContextSection.ooc) {
        return false;
      }
      if (req.disabledPresetBlockIds.contains(c.identifier)) return true;
      if (req.disabledBlockSources.contains(c.source) ||
          req.disabledBlockSources.contains(c.identifier)) {
        return true;
      }
      return false;
    }

    final Map<_StructuredCandidate, _StructuredDecision> results =
        <_StructuredCandidate, _StructuredDecision>{};
    int used = 0;

    // 1. Player input reserved first, never trimmed.
    final int inputTokens = _estimator.estimate(inputText);
    if (playerCandidate != null) {
      results[playerCandidate] = _StructuredDecision(
        decision: BlockDecision.kept,
        text: inputText,
        tokens: inputTokens,
      );
      used += inputTokens;
    } else {
      entries.add(const TraceEntry(
        section: ContextSection.playerInput,
        source: 'player',
        decision: BlockDecision.kept,
        tokens: 0,
        identifier: 'playerInput',
        role: 'user',
      ));
    }
    if (inputTokens > limit * 0.6) {
      warnings.add('player input is very large (${inputTokens}t); reply quality may degrade');
    }

    // 2. Director note reserved next (rendered after tail blocks, before prefill).
    int noteTokens = 0;
    if (directorCandidate != null) {
      noteTokens = _estimator.estimate(oocText);
      results[directorCandidate] = _StructuredDecision(
        decision: BlockDecision.kept,
        text: oocText,
        tokens: noteTokens,
      );
      used += noteTokens;
    }
    if (inputTokens + noteTokens > limit) {
      warnings.add(
        'player input and director note alone use ${inputTokens + noteTokens}t '
        'of the ${limit}t input budget',
      );
    }

    // 2.5 Active prefill reserved so policy-mandated prefill is never evicted.
    if (prefillCandidate != null && prefillActive) {
      final int pt = _estimator.estimate(effectivePrefill);
      results[prefillCandidate] = _StructuredDecision(
        decision: BlockDecision.kept,
        text: effectivePrefill,
        tokens: pt,
      );
      used += pt;
    }

    // 3. Protected blocks reserved up front regardless of prompt_order position.
    final List<_StructuredCandidate> protectedList = <_StructuredCandidate>[
      for (final _StructuredCandidate c in allCandidates)
        if (!nonOptional.contains(c) &&
            c.protectedBlock &&
            c.preDecision == null &&
            !isTempDisabled(c))
          c,
    ]..sort((_StructuredCandidate a, _StructuredCandidate b) => a.seqId.compareTo(b.seqId));
    for (final _StructuredCandidate c in protectedList) {
      final int t = _estimator.estimate(c.text);
      results[c] = _StructuredDecision(
        decision: BlockDecision.kept,
        text: c.text,
        tokens: t,
      );
      used += t;
    }
    if (used > limit) {
      warnings.add(
        'protected blocks overflow budget: $used / $limit tokens（受保护内容超预算，已完整保留）',
      );
    }

    // 4. Optional ceiling carves out transcript reserve without touching protected.
    final bool hasTranscript = transcriptCandidates.isNotEmpty;
    final int transcriptReserve =
        hasTranscript ? (limit * s.effectiveTranscriptReserveRatio).round() : 0;
    final int optionalCeiling = math.max(used, limit - transcriptReserve);
    final Map<String, int> categoryCaps = <String, int>{
      if (s.memoryBudgetRatio > 0) 'memory': (limit * s.memoryBudgetRatio).round(),
      if (s.loreBudgetRatio > 0) 'lore': (limit * s.loreBudgetRatio).round(),
      if (s.pluginBudgetRatio > 0) 'plugin': (limit * s.pluginBudgetRatio).round(),
    };
    final Map<String, int> categoryUsed = <String, int>{};

    final List<_StructuredCandidate> optionalList = <_StructuredCandidate>[
      for (final _StructuredCandidate c in allCandidates)
        if (!nonOptional.contains(c) &&
            !c.protectedBlock &&
            c.preDecision == null &&
            !isTempDisabled(c))
          c,
    ]..sort((_StructuredCandidate a, _StructuredCandidate b) {
        final int p = a.budgetPriority.compareTo(b.budgetPriority);
        return p != 0 ? p : a.seqId.compareTo(b.seqId);
      });

    for (final _StructuredCandidate c in optionalList) {
      final int t = _estimator.estimate(c.text);
      final String? group = c.budgetGroup;
      final int? cap = group == null ? null : categoryCaps[group];
      final int? groupRoom = cap == null ? null : cap - (categoryUsed[group] ?? 0);
      final int baseRoom = math.min(optionalCeiling, limit) - used;
      final String capReason = groupRoom != null && group != null && groupRoom < baseRoom
          ? 'category_cap:$group'
          : 'budget';
      final int room = groupRoom == null ? baseRoom : math.min(baseRoom, groupRoom);
      void charge(int tokens) {
        used += tokens;
        if (group != null) categoryUsed[group] = (categoryUsed[group] ?? 0) + tokens;
      }

      if (room <= 0) {
        results[c] = _StructuredDecision(
          decision: BlockDecision.dropped,
          text: c.text,
          tokens: 0,
          originalTokens: t,
          reason: capReason,
          note: group != null ? '$group budget: $capReason' : null,
        );
        continue;
      }
      if (t <= room) {
        charge(t);
        results[c] = _StructuredDecision(
          decision: BlockDecision.kept,
          text: c.text,
          tokens: t,
        );
        continue;
      }
      final String? compact = c.compactText;
      if (compact != null && compact.trim().isNotEmpty) {
        final int ct = _estimator.estimate(compact);
        if (ct > 0 && ct <= room) {
          charge(ct);
          results[c] = _StructuredDecision(
            decision: BlockDecision.trimmed,
            text: compact,
            tokens: ct,
            originalTokens: t,
            reason: capReason,
            note: 'contract compacted to fit budget ($room left)',
          );
          continue;
        }
      }
      if (c.trimOnBudget && room > 120) {
        final String cut = _estimator.truncateTail(c.text, room);
        final int cutTokens = _estimator.estimate(cut);
        if (cutTokens > 0) {
          charge(cutTokens);
          results[c] = _StructuredDecision(
            decision: BlockDecision.trimmed,
            text: cut,
            tokens: cutTokens,
            originalTokens: t,
            reason: 'budget',
            note: 'budget remaining $room',
          );
          continue;
        }
      }
      results[c] = _StructuredDecision(
        decision: BlockDecision.dropped,
        text: c.text,
        tokens: 0,
        originalTokens: t,
        reason: capReason,
        note: group != null ? '$group budget: $capReason' : null,
      );
    }

    // Pre-decided rows (disabled / state_off / temporarily_disabled / empty / etc.).
    for (final _StructuredCandidate c in allCandidates) {
      if (results.containsKey(c)) continue;
      final bool td = c.preDecision == null && isTempDisabled(c);
      final String reason = c.preDecision != null
          ? (c.preReason ?? 'disabled')
          : (td ? 'temporarily_disabled' : (c.text.trim().isEmpty ? 'empty' : 'budget'));
      final String originalText = c.rawText ?? c.text;
      results[c] = _StructuredDecision(
        decision: BlockDecision.dropped,
        text: originalText,
        tokens: 0,
        originalTokens: _estimator.estimate(originalText),
        reason: reason,
        temporarilyDisabled: td || c.temporarilyDisabled,
        note: c.preReason == 'marker_disabled' ? 'marker disabled by user/preset' : null,
      );
    }

    // 5. Transcript newest-first; trim one boundary message then drop older.
    bool transcriptCut = false;
    for (int i = transcriptCandidates.length - 1; i >= 0; i -= 1) {
      final _StructuredCandidate c = transcriptCandidates[i];
      final int t = _estimator.estimate(c.text);
      if (!transcriptCut && used + t <= limit) {
        used += t;
        results[c] = _StructuredDecision(
          decision: BlockDecision.kept,
          text: c.text,
          tokens: t,
        );
        continue;
      }
      final int room = limit - used;
      if (!transcriptCut && room > 120) {
        final String cut = _estimator.truncateTail(c.text, room);
        final int cutTokens = _estimator.estimate(cut);
        if (cutTokens > 0) {
          used += cutTokens;
          results[c] = _StructuredDecision(
            decision: BlockDecision.trimmed,
            text: cut,
            tokens: cutTokens,
            originalTokens: t,
            reason: 'budget',
            note: 'budget remaining $room',
          );
          transcriptCut = true;
          continue;
        }
      }
      results[c] = _StructuredDecision(
        decision: BlockDecision.dropped,
        text: c.text,
        tokens: 0,
        originalTokens: t,
        reason: 'budget',
      );
      transcriptCut = true;
    }

    // Base chat sequence = surviving transcript (unmerged) + player input.
    bool isLive(_StructuredCandidate c) {
      final BlockDecision d = results[c]!.decision;
      return d == BlockDecision.kept || d == BlockDecision.trimmed;
    }

    final List<_StructuredCandidate> baseCandidates = <_StructuredCandidate>[
      for (final _StructuredCandidate c in transcriptCandidates)
        if (isLive(c)) c,
      if (playerCandidate != null) playerCandidate,
    ];
    final int baseChatLen = baseCandidates.length;
    final List<_StructuredCandidate> baseOrderAll = <_StructuredCandidate>[
      ...transcriptCandidates,
      if (playerCandidate != null) playerCandidate,
    ];

    final Map<int, List<_StructuredCandidate>> byPos = <int, List<_StructuredCandidate>>{};
    for (final _StructuredCandidate c in depthCandidates) {
      final int d = (c.depth ?? 0) < 0 ? 0 : (c.depth ?? 0);
      int pos = baseChatLen - d;
      if (pos < 0) pos = 0;
      if (pos > baseChatLen) pos = baseChatLen;
      final _StructuredDecision r = results[c]!;
      r.position = pos;
      if (isLive(c) && d > baseChatLen) {
        r.depthOverflow = true;
        final String who = c.kind == 'preset'
            ? '预设块 ${c.identifier}'
            : (c.identifier == 'authors_note' ? '作者注' : '${c.label}（${c.identifier}）');
        warnings.add('$who depth 超出历史长度，已放在 chatHistory 最前');
      }
      (byPos[pos] ??= <_StructuredCandidate>[]).add(c);
    }
    for (final List<_StructuredCandidate> list in byPos.values) {
      list.sort((_StructuredCandidate a, _StructuredCandidate b) {
        final int byOrder = (a.injectionOrder ?? 0).compareTo(b.injectionOrder ?? 0);
        return byOrder != 0 ? byOrder : a.seqId.compareTo(b.seqId);
      });
    }

    // Render ordered items + matching trace entries. `messages` is derived from
    // kept/trimmed items afterwards, so the 1:1 identity holds by construction.
    final Set<_StructuredCandidate> emittedRows = <_StructuredCandidate>{};
    final List<CompiledPromptItem> orderedItems = <CompiledPromptItem>[];

    void emitCandidate(_StructuredCandidate c) {
      if (!emittedRows.add(c)) return;
      final _StructuredDecision d = results[c]!;
      final bool live = isLive(c);
      final String itemText = live ? d.text : (c.rawText ?? d.text);
      final int itemTokens = live ? d.tokens : 0;
      final int? origTokens = live
          ? (d.decision == BlockDecision.trimmed ? (d.originalTokens ?? itemTokens) : null)
          : (d.originalTokens ?? _estimator.estimate(itemText));
      final String? itemReason =
          d.reason ?? (d.depthOverflow && live ? 'depth_exceeds_history_front' : null);
      final int? itemDepth = c.atDepth ? (c.depth ?? 0) : null;
      final bool td = d.temporarilyDisabled || c.temporarilyDisabled;
      final List<String> notes = <String>[
        if (c.traceNote != null && c.traceNote!.isNotEmpty) c.traceNote!,
        if (d.note != null && d.note!.isNotEmpty) d.note!,
        if (d.depthOverflow && live) 'depth_exceeds_history_front',
      ];
      final String? note = notes.isEmpty ? null : notes.join('; ');
      orderedItems.add(CompiledPromptItem(
        identifier: c.identifier,
        label: c.label,
        source: c.source,
        kind: c.kind,
        role: c.role,
        text: itemText,
        tokens: itemTokens,
        originalTokens: origTokens,
        depth: itemDepth,
        injectionOrder: c.injectionOrder,
        decision: d.decision,
        reason: itemReason,
        protectedBlock: c.protectedBlock,
        temporarilyDisabled: td,
        messageId: c.messageId,
        seq: c.seq,
        name: c.name,
        beforeText: regexMeta[c]?.before,
        regexHitCount: regexMeta[c]?.hits ?? 0,
        regexRuleCount: regexMeta[c]?.rules ?? 0,
        loreEntryId: loreIdByCandidate[c],
        reasonDetail: detailByCandidate[c],
      ));
      entries.add(TraceEntry(
        section: c.section,
        source: c.source,
        decision: d.decision,
        tokens: itemTokens,
        originalTokens: origTokens,
        messageId: c.messageId,
        seq: c.seq,
        note: note,
        reason: live ? (d.decision == BlockDecision.trimmed ? d.reason : null) : d.reason,
        candidateKind: c.candidateKind,
        pluginId: c.pluginId,
        identifier: c.identifier,
        role: c.role,
        depth: itemDepth,
        protectedBlock: c.protectedBlock,
        temporarilyDisabled: td,
      ));
    }

    final Set<String> emittedGroups = <String>{};
    void emitGroup(String key) {
      if (!emittedGroups.add(key)) return;
      for (final _StructuredCandidate c in groups[key] ?? const <_StructuredCandidate>[]) {
        emitCandidate(c);
      }
    }

    bool chatEmitted = false;
    void emitChatWithMissingPrefix() {
      if (chatEmitted) return;
      chatEmitted = true;
      for (final String key in _kContentMarkerOrder) {
        if (!presentKeys.contains(key)) {
          emitGroup(key);
          if (key == 'scenario') emitGroup('stateExtras');
          if (key == 'worldInfoAfter') emitGroup('afterWorldExtras');
        }
      }
      int baseIdx = 0;
      for (final _StructuredCandidate c in baseOrderAll) {
        if (isLive(c)) {
          for (final _StructuredCandidate dc in byPos[baseIdx] ?? const <_StructuredCandidate>[]) {
            emitCandidate(dc);
          }
          emitCandidate(c);
          baseIdx += 1;
        } else {
          emitCandidate(c);
        }
      }
      for (final _StructuredCandidate dc in byPos[baseChatLen] ?? const <_StructuredCandidate>[]) {
        emitCandidate(dc);
      }
    }

    bool afterMainEmitted = false;
    void emitAfterMainOnce() {
      if (afterMainEmitted) return;
      afterMainEmitted = true;
      emitGroup('afterMainGroup');
    }

    if (cardSysStartCandidate != null) emitCandidate(cardSysStartCandidate);
    if (!hasMainBlock) emitAfterMainOnce();

    for (int pIdx = 0; pIdx < plan.blocks.length; pIdx += 1) {
      if (!hasChatMarker && chatFallbackIdx == pIdx) emitChatWithMissingPrefix();
      final PresetPromptBlock b = plan.blocks[pIdx];
      if (_isMarkerBlock(b)) {
        final String key = _markerKeyOf(b);
        if (key == 'chatHistory') {
          emitChatWithMissingPrefix();
        } else if (groups.containsKey(key)) {
          emitGroup(key);
          if (key == 'scenario') emitGroup('stateExtras');
          if (key == 'worldInfoAfter') emitGroup('afterWorldExtras');
        } else {
          for (final _StructuredCandidate c
              in orderCandidates[pIdx] ?? const <_StructuredCandidate>[]) {
            emitCandidate(c);
          }
        }
        continue;
      }
      for (final _StructuredCandidate c
          in orderCandidates[pIdx] ?? const <_StructuredCandidate>[]) {
        emitCandidate(c);
      }
      if (b.identifier == 'main' && !b.atDepth) emitAfterMainOnce();
    }
    if (!hasChatMarker) emitChatWithMissingPrefix();
    emitAfterMainOnce();
    emitGroup('stateExtras');
    emitGroup('afterWorldExtras');

    // Director note goes after post-history tail blocks and before prefill.
    if (directorCandidate != null) emitCandidate(directorCandidate);
    if (prefillCandidate != null) emitCandidate(prefillCandidate);
    for (final _StructuredCandidate c in unlistedCandidates) {
      emitCandidate(c);
    }
    // Safety net: any candidate not placed above still appears once.
    for (final _StructuredCandidate c in allCandidates) {
      emitCandidate(c);
    }

    // Recall / lore scan diagnostics not represented in panel rows.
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

    final List<PromptMessage> messages = <PromptMessage>[
      for (final CompiledPromptItem item in orderedItems)
        if (item.decision == BlockDecision.kept || item.decision == BlockDecision.trimmed)
          item.toMessage(),
    ];

    final StringBuffer prefixBuf = StringBuffer();
    for (final PromptMessage m in messages) {
      if (m.role != 'system') break;
      if (prefixBuf.isNotEmpty) prefixBuf.write('\n\n');
      prefixBuf.write(m.content);
    }
    final String prefixText = prefixBuf.toString();
    final int cacheableTokens = prefixText.isEmpty ? 0 : _estimator.estimate(prefixText);
    final int totalTokens = messages.fold(
      0,
      (int a, PromptMessage m) => a + _estimator.estimate(m.content),
    );
    if (totalTokens > limit * 0.9 && used <= limit) {
      warnings.add('context is nearly full: $totalTokens / $limit tokens');
    }

    int loreUsed = 0;
    int loreProtectedSum = 0;
    for (final CompiledPromptItem item in orderedItems) {
      if (item.kind != 'lore') continue;
      if (item.decision != BlockDecision.kept && item.decision != BlockDecision.trimmed) {
        continue;
      }
      loreUsed += item.tokens;
      if (item.protectedBlock) loreProtectedSum += item.tokens;
    }
    final int loreTarget = categoryCaps['lore'] ?? 0;
    if (loreTarget > 0 && loreUsed > loreTarget) {
      warnings.add(
        '世界书目标预算 $loreTarget / 实际使用 $loreUsed（含保护条目 $loreProtectedSum），已优先保留关键条目',
      );
    }

    return CompiledPrompt(
      messages: messages,
      trace: GenerationTrace(
        budgetTokens: budget,
        reservedOutputTokens: reserved,
        entries: entries,
        warnings: warnings,
        prefixHash: prefixText.isEmpty
            ? ''
            : sha256.convert(utf8.encode(prefixText)).toString().substring(0, 16),
        cacheableTokens: cacheableTokens,
        volatileTokens: math.max(0, totalTokens - cacheableTokens),
        loreTargetBudget: loreTarget,
        loreUsedTokens: loreUsed,
        loreProtectedTokens: loreProtectedSum,
      ),
      stateRevision: req.state.revision,
      items: orderedItems,
      missingMarkers: missingMarkers,
      prefillText: prefillText,
      prefillMapped: prefillMapped,
      macroSnapshot: macroState.toSnapshot(),
    );
  }

  /// P-06: split `mes_example` on `<START>` into complete multi-turn example
  /// blocks. Core top-3 relevant blocks travel in the protected main example
  /// candidate; remaining whole blocks compete as separate non-trimmable units.
  List<_StructuredCandidate> _buildDialogueExampleCandidates({
    required String rawMesExample,
    required MacroContext ctx,
    required String Function(String, MacroContext, [String]) cleanMacro,
    required CompileRequest req,
    required _StructuredCandidate Function({
      required String identifier,
      required String label,
      required String source,
      required String kind,
      required String role,
      required String text,
      required ContextSection section,
      required int budgetPriority,
      String? name,
      String? messageId,
      int? seq,
      bool protectedBlock,
      String? budgetGroup,
      String? pluginId,
      String? candidateKind,
      bool atDepth,
      int? depth,
      int? injectionOrder,
      String? compactText,
      bool trimOnBudget,
      String? traceNote,
      BlockDecision? preDecision,
      String? preReason,
      bool temporarilyDisabled,
      String? rawText,
      String? markerSlotKey,
      String? loreEntryId,
    }) make,
    required String label,
    required String role,
  }) {
    final List<String> parts = rawMesExample
        .split(RegExp(r'<START>', caseSensitive: false))
        .map((String s) => s.trim())
        .where((String s) => s.isNotEmpty)
        .toList(growable: false);
    if (parts.isEmpty) return const <_StructuredCandidate>[];

    final String contextText =
        '${req.playerInput}\n${req.transcript.reversed.take(4).map((Message m) => m.content).join('\n')}';
    final Set<String> terms = <String>{};
    for (final RegExpMatch m in RegExp(r'[A-Za-z0-9]{2,}').allMatches(contextText)) {
      terms.add(m.group(0)!.toLowerCase());
    }
    for (final RegExpMatch m in RegExp(r'[\u4e00-\u9fa5]{2,}').allMatches(contextText)) {
      final String run = m.group(0)!;
      for (int i = 0; i + 2 <= run.length && i < 60; i += 1) {
        terms.add(run.substring(i, i + 2));
      }
    }
    final List<int> indices = List<int>.generate(parts.length, (int i) => i);
    int scoreOf(int idx) {
      final String lower = parts[idx].toLowerCase();
      int score = 0;
      for (final String t in terms) {
        if (lower.contains(t)) score += 1;
      }
      return score;
    }

    indices.sort((int a, int b) {
      final int byScore = scoreOf(b).compareTo(scoreOf(a));
      return byScore != 0 ? byScore : a.compareTo(b);
    });
    final List<int> coreIdx = indices.take(3).toList()..sort();
    final List<int> extraIdx = indices.skip(3).toList();
    final bool hasLeadingStart = rawMesExample.trimLeft().toLowerCase().startsWith('<start>');
    final String leadingTag = hasLeadingStart ? '<START>\n' : '';

    final List<_StructuredCandidate> out = <_StructuredCandidate>[
      if (coreIdx.isNotEmpty)
        make(
          identifier: 'dialogueExamples',
          label: label,
          source: 'card.mesExample',
          kind: 'character',
          role: role,
          text: leadingTag +
              coreIdx
                  .map((int i) => cleanMacro(parts[i], ctx, 'mesExample_$i'))
                  .join('\n<START>\n'),
          section: ContextSection.worldFacts,
          budgetPriority: 19,
          protectedBlock: true,
          traceNote: 'mes_example top-${coreIdx.length} complete blocks (relevance-ranked)',
          markerSlotKey: 'dialogueExamples',
        ),
      for (int n = 0; n < extraIdx.length; n += 1)
        make(
          identifier: 'dialogueExamplesExtra_${extraIdx[n]}',
          label: '$label #${extraIdx[n] + 1}',
          source: 'card.mesExample',
          kind: 'character',
          role: role,
          text: cleanMacro(parts[extraIdx[n]], ctx, 'mesExample_${extraIdx[n]}'),
          section: ContextSection.worldFacts,
          budgetPriority: 28 + n,
          protectedBlock: false,
          trimOnBudget: false,
          traceNote: 'whole example block; never half-trimmed',
        ),
    ];
    return out;
  }

  static bool chatAfterPlanIndex(PresetPromptPlan plan, int pIdx) {
    int chatIdx = -1;
    for (int i = 0; i < plan.blocks.length; i += 1) {
      if (_isChatMarkerBlock(plan.blocks[i])) {
        chatIdx = i;
        break;
      }
    }
    if (chatIdx >= 0) return pIdx > chatIdx;
    final PresetPromptBlock b = plan.blocks[pIdx];
    return b.identifier == 'jailbreak' || b.identifier == 'postHistory';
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

class _StructuredCandidate {
  _StructuredCandidate({
    required this.identifier,
    required this.label,
    required this.source,
    required this.kind,
    required this.role,
    required this.text,
    required this.section,
    required this.budgetPriority,
    required this.seqId,
    this.name,
    this.messageId,
    this.seq,
    this.protectedBlock = false,
    this.budgetGroup,
    this.pluginId,
    this.candidateKind,
    this.atDepth = false,
    this.depth,
    this.injectionOrder,
    this.compactText,
    this.trimOnBudget = false,
    this.traceNote,
    this.preDecision,
    this.preReason,
    this.temporarilyDisabled = false,
    this.rawText,
    this.markerSlotKey,
  });

  final String identifier;
  final String label;
  final String source;
  final String kind;
  final String role;
  final String text;
  final ContextSection section;
  final int budgetPriority;
  final int seqId;
  final String? name;
  final String? messageId;
  final int? seq;
  final bool protectedBlock;
  final String? budgetGroup;
  final String? pluginId;
  final String? candidateKind;
  final bool atDepth;
  final int? depth;
  final int? injectionOrder;
  final String? compactText;
  final bool trimOnBudget;
  final String? traceNote;
  BlockDecision? preDecision;
  String? preReason;
  final bool temporarilyDisabled;
  final String? rawText;
  final String? markerSlotKey;
}

class _StructuredDecision {
  _StructuredDecision({
    required this.decision,
    required this.text,
    required this.tokens,
    this.originalTokens,
    this.reason,
    this.note,
    this.temporarilyDisabled = false,
  });

  final BlockDecision decision;
  final String text;
  final int tokens;
  final int? originalTokens;
  final String? reason;
  final String? note;
  final bool temporarilyDisabled;
  int position = 0;
  bool depthOverflow = false;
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
