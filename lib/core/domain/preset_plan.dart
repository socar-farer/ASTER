import 'preset.dart';

/// One ordered block in a resolved [PresetPromptPlan].
///
/// Pure domain data shared by the preset editor/bridge and `ContextCompiler`.
/// [depth] is used when [atDepth] is true; [injectionOrder] orders multiple
/// blocks injected at the same depth (larger order lands closer to the newest
/// message). [marker] carries the marker slot name when [isMarker] is true.
class PresetPromptBlock {
  const PresetPromptBlock({
    required this.identifier,
    required this.name,
    this.content = '',
    this.role = 'system',
    this.enabled = true,
    this.isMarker = false,
    this.marker = '',
    this.depth = 4,
    this.injectionOrder = 0,
    this.atDepth = false,
    this.systemPrompt = false,
    this.budgetProtected,
    this.prefill = '',
    this.forked = false,
    this.raw = const <String, Object?>{},
  });

  final String identifier;
  final String name;
  final String content;
  final String role;
  final bool enabled;
  final bool isMarker;
  final String marker;
  final int depth;
  final int injectionOrder;
  final bool atDepth;
  final bool systemPrompt;
  final bool? budgetProtected;
  final String prefill;
  final bool forked;
  final Map<String, Object?> raw;

  String get markerKey => marker.isNotEmpty ? marker : identifier;

  /// Preset main prompt and jailbreak are protected unless explicitly opted out.
  bool get effectiveProtected =>
      budgetProtected ?? (identifier == 'main' || identifier == 'jailbreak');

  static PresetPromptBlock fromPresetBlock(PresetBlock b) => PresetPromptBlock(
        identifier: b.identifier,
        name: b.name,
        content: b.content,
        role: b.role,
        enabled: b.enabled,
        isMarker: b.isMarker,
        marker: b.marker,
        depth: b.depth < 0 ? 0 : b.depth,
        injectionOrder: b.injectionOrder,
        atDepth: b.atDepth,
        systemPrompt: b.systemPrompt,
        budgetProtected: b.budgetProtected,
        prefill: b.prefill,
        forked: b.forked,
        raw: b.rawExtensions,
      );
}

/// A preset resolved for one prompt compile: active `prompt_order` sequence,
/// top-level prefill, author's note and sampling metadata.
class PresetPromptPlan {
  const PresetPromptPlan({
    this.presetId = '',
    this.presetName = '',
    this.blocks = const <PresetPromptBlock>[],
    this.unlistedBlocks = const <PresetPromptBlock>[],
    this.promptOrder = const <String>[],
    this.prefill = '',
    this.authorsNote = '',
    this.authorsNoteDepth = 4,
    this.authorsNoteRole = 'system',
    this.sampling = const <String, Object?>{},
    this.raw = const <String, Object?>{},
  });

  final String presetId;
  final String presetName;

  /// Ordered blocks to assemble (already filtered by `prompt_order`).
  final List<PresetPromptBlock> blocks;

  /// Stored blocks intentionally absent from `prompt_order` (never injected).
  final List<PresetPromptBlock> unlistedBlocks;
  final List<String> promptOrder;
  final String prefill;
  final String authorsNote;
  final int authorsNoteDepth;
  final String authorsNoteRole;
  final Map<String, Object?> sampling;
  final Map<String, Object?> raw;

  static PresetPromptPlan fromPreset(
    Preset preset, {
    String authorNoteRole = 'system',
  }) {
    final Map<String, PresetBlock> byId = <String, PresetBlock>{
      for (final PresetBlock b in preset.blocks) b.identifier: b,
    };
    final List<PresetPromptBlock> ordered = <PresetPromptBlock>[];
    final Set<String> used = <String>{};
    if (preset.promptOrder.isNotEmpty) {
      for (final String id in preset.promptOrder) {
        final PresetBlock? b = byId[id];
        if (b == null || !used.add(id)) continue;
        ordered.add(PresetPromptBlock.fromPresetBlock(b));
      }
    } else {
      for (final PresetBlock b in preset.blocks) {
        if (!used.add(b.identifier)) continue;
        ordered.add(PresetPromptBlock.fromPresetBlock(b));
      }
    }
    final List<PresetPromptBlock> unlisted = <PresetPromptBlock>[
      for (final PresetBlock b in preset.blocks)
        if (!used.contains(b.identifier)) PresetPromptBlock.fromPresetBlock(b),
    ];
    return PresetPromptPlan(
      presetId: preset.id,
      presetName: preset.name,
      blocks: ordered,
      unlistedBlocks: unlisted,
      promptOrder: List<String>.unmodifiable(ordered.map((PresetPromptBlock b) => b.identifier)),
      prefill: preset.prefill,
      authorsNote: preset.authorsNote,
      authorsNoteDepth: preset.authorsNoteDepth < 0 ? 0 : preset.authorsNoteDepth,
      authorsNoteRole: authorNoteRole,
      sampling: preset.samplingJson,
      raw: preset.rawExtensions,
    );
  }
}
