import 'dart:convert';

import 'cast_proposal.dart';
import 'state_patch.dart';
import 'story_state.dart';
import 'world.dart';

/// Inputs a deterministic action parser/validator may read. No I/O, no clock:
/// every action is a pure proposal over these values.
class ActionContext {
  const ActionContext({
    required this.state,
    this.prose = '',
    this.baseRevision,
    this.turnId,
    this.cast = const <Character>[],
    this.personaName = '',
    this.narratorName = '',
  });

  final StoryState state;
  final String prose;
  final int? baseRevision;
  final String? turnId;
  final List<Character> cast;
  final String personaName;
  final String narratorName;
}

class ActionIssue {
  const ActionIssue({required this.code, required this.message, this.severity = 'warning'});

  final String code;
  final String message;
  final String severity;

  bool get isError => severity == 'error';

  @override
  String toString() => '$severity:$code $message';
}

class ActionValidation {
  const ActionValidation({
    required this.ok,
    this.payload,
    this.issues = const <ActionIssue>[],
  });

  final bool ok;
  final Object? payload;
  final List<ActionIssue> issues;

  static const ActionValidation empty = ActionValidation(ok: true);
}

/// Declarative contract for one model-emitted fenced block.
class ActionSpec {
  const ActionSpec({
    required this.name,
    required this.fenceTag,
    required this.schemaVersion,
    required this.traceSource,
    required this.parse,
    required this.validate,
    this.commitNote = '',
  });

  final String name;
  final String fenceTag;
  final int schemaVersion;
  final String traceSource;

  /// Turns raw block text into a candidate payload (may return null on bad JSON).
  final Object? Function(String block, ActionContext ctx) parse;

  /// Deterministic validation of the parsed payload.
  final ActionValidation Function(Object? payload, ActionContext ctx) validate;

  /// Human-readable description of what commit does (the actual write stays in
  /// the existing DAO/service transaction).
  final String commitNote;
}

/// A parsed, validated (or rejected) proposal with provenance.
class ActionProposal {
  const ActionProposal({
    required this.spec,
    required this.sourceTurnId,
    required this.validation,
    this.messageId,
    this.rawBlock = '',
  });

  final ActionSpec spec;
  final String? sourceTurnId;
  final String? messageId;
  final ActionValidation validation;
  final String rawBlock;

  bool get accepted => validation.ok && validation.payload != null;

  String get traceReason {
    if (validation.ok) return 'accepted';
    for (final ActionIssue i in validation.issues) {
      if (i.isError) return i.code;
    }
    return 'rejected';
  }
}

/// Registry of the three structured model actions: state patch, cast proposal
/// and outline report. Existing fenced formats stay unchanged; this is a thin
/// uniform contract on top so parsing/validation/trace can be tested together.
class ActionRegistry {
  ActionRegistry({List<ActionSpec>? specs}) : _specs = specs ?? defaultSpecs;

  final List<ActionSpec> _specs;

  static final ActionSpec statePatch = ActionSpec(
    name: 'state.patch',
    fenceTag: 'state',
    schemaVersion: 1,
    traceSource: 'action.state',
    commitNote: 'validated by PatchEngine and committed in TurnDao.commit',
    parse: (String block, ActionContext ctx) => StatePatch.parseModelBlock(
      block,
      baseRevision: ctx.baseRevision ?? ctx.state.revision,
      turnId: ctx.turnId,
    ),
    validate: (Object? payload, ActionContext ctx) {
      if (payload is! StatePatch) {
        return const ActionValidation(
          ok: false,
          issues: <ActionIssue>[ActionIssue(code: 'invalid_payload', message: 'not a state patch', severity: 'error')],
        );
      }
      final PatchValidation check = const PatchEngine().validate(
        ctx.state,
        payload,
        prose: ctx.prose,
        source: payload.source,
      );
      return ActionValidation(
        ok: check.ok,
        payload: payload,
        issues: <ActionIssue>[
          for (final PatchIssue i in check.issues)
            ActionIssue(
              code: i.code,
              message: i.message,
              severity: i.isError ? 'error' : 'warning',
            ),
        ],
      );
    },
  );

  static final ActionSpec castPropose = ActionSpec(
    name: 'cast.propose',
    fenceTag: 'cast',
    schemaVersion: 1,
    traceSource: 'action.cast',
    commitNote: 'persisted in character_proposals inside TurnDao.commit',
    parse: (String block, ActionContext ctx) => CastProposalParser.parse(block),
    validate: (Object? payload, ActionContext ctx) {
      if (payload is! List<CastProposalDraft>) {
        return const ActionValidation(
          ok: false,
          issues: <ActionIssue>[ActionIssue(code: 'invalid_payload', message: 'not a cast proposal', severity: 'error')],
        );
      }
      final CastValidationResult check = CastProposalValidator.validate(
        payload,
        cast: ctx.cast,
        prose: ctx.prose,
        personaName: ctx.personaName,
        narratorName: ctx.narratorName,
      );
      return ActionValidation(
        ok: check.rejected.isEmpty && check.accepted.isNotEmpty,
        payload: check.accepted,
        issues: <ActionIssue>[
          for (final CastProposalRejection r in check.rejected)
            ActionIssue(code: r.code, message: r.message, severity: 'error'),
        ],
      );
    },
  );

  static final ActionSpec outlineReport = ActionSpec(
    name: 'outline.report',
    fenceTag: 'outline',
    schemaVersion: 1,
    traceSource: 'action.outline',
    commitNote: 'applied by OutlineService.applyReport with min-turns gate',
    parse: (String block, ActionContext ctx) {
      try {
        final Object? decoded = jsonDecode(block.trim());
        if (decoded is! Map) return null;
        final Object? done = decoded['done'];
        if (done is! List) return null;
        return done
            .map((Object? e) => e is int ? e : int.tryParse(e.toString()))
            .whereType<int>()
            .toList(growable: false);
      } on FormatException {
        return null;
      }
    },
    validate: (Object? payload, ActionContext ctx) {
      if (payload is! List<int>) {
        return const ActionValidation(
          ok: false,
          issues: <ActionIssue>[ActionIssue(code: 'invalid_output', message: 'malformed outline report', severity: 'error')],
        );
      }
      final List<int> valid = payload.where((int n) => n > 0).toList(growable: false);
      return ActionValidation(
        ok: valid.isNotEmpty,
        payload: valid,
        issues: valid.isEmpty
            ? const <ActionIssue>[
                ActionIssue(code: 'empty_report', message: 'no valid node numbers', severity: 'error'),
              ]
            : const <ActionIssue>[],
      );
    },
  );

  static final List<ActionSpec> defaultSpecs = <ActionSpec>[
    statePatch,
    castPropose,
    outlineReport,
  ];

  List<ActionSpec> get specs => List<ActionSpec>.unmodifiable(_specs);

  ActionSpec? byFenceTag(String tag) {
    final String needle = tag.trim().toLowerCase();
    for (final ActionSpec s in _specs) {
      if (s.fenceTag == needle) return s;
    }
    return null;
  }

  ActionSpec? byName(String name) {
    for (final ActionSpec s in _specs) {
      if (s.name == name) return s;
    }
    return null;
  }

  /// Parses and validates one block. Returns null when [tag] is unknown.
  ActionProposal? parseBlock({
    required String tag,
    required String? block,
    required ActionContext ctx,
    String? turnId,
    String? messageId,
  }) {
    final ActionSpec? spec = byFenceTag(tag);
    if (spec == null) return null;
    if (block == null || block.trim().isEmpty) {
      return ActionProposal(
        spec: spec,
        sourceTurnId: turnId,
        messageId: messageId,
        validation: ActionValidation(
          ok: false,
          issues: const <ActionIssue>[
            ActionIssue(code: 'empty_block', message: 'block is empty', severity: 'warning'),
          ],
        ),
      );
    }
    final Object? payload = spec.parse(block, ctx);
    final ActionValidation validation = spec.validate(payload, ctx);
    return ActionProposal(
      spec: spec,
      sourceTurnId: turnId,
      messageId: messageId,
      validation: validation,
      rawBlock: block,
    );
  }
}
