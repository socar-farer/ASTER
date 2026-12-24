// Preview one parsed character card before it becomes rows in the database.
//
// The sheet is deliberately read-only: it shows what the parser found (portrait,
// tags, counts, the two long fields the card is really about) and collects the
// two decisions the wizard cannot infer — whether alternate greetings join the
// openings, and whether the card lands in a new world or an existing one.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/world.dart';
import '../../core/services/app_runtime.dart';
import '../../core/tavern/character_card.dart';
import '../../l10n/strings.dart';
import '../art/art.dart';

/// A card that parsed successfully, plus the bytes it came from.
///
/// [pngBytes] is kept because the card's own art is the only portrait the import
/// can offer; it is written to the image folder once the user confirms.
class ImportedCard {
  const ImportedCard({
    required this.fileName,
    required this.card,
    this.pngBytes,
  });

  final String fileName;
  final CharacterCard card;

  /// Original PNG bytes when the card came from a `.png` file.
  final Uint8List? pngBytes;

  /// Card name, falling back to the file name so a nameless card is still
  /// identifiable in the list.
  String get displayName {
    final String name = card.name.trim();
    return name.isEmpty ? fileName : name;
  }
}

/// What the user chose in the preview sheet.
class CardImportDecision {
  const CardImportDecision({
    required this.useAlternateGreetings,
    this.importEmbeddedBook = true,
    this.worldId,
    this.existingPersonaId,
    this.newPersonaName = '',
    this.newPersonaDescription = '',
    this.injectCreatorNotes = false,
    this.writeScenarioToWorldSetting = false,
    this.cardSystemPromptMode = 'mergeWithMain',
  });

  final bool useAlternateGreetings;

  /// Whether the card's `character_book` becomes world lore.
  final bool importEmbeddedBook;

  /// `null` means "create a world named after the card".
  final String? worldId;

  /// Existing Persona chosen in the preview (null = create a clean Persona).
  final String? existingPersonaId;

  final String newPersonaName;
  final String newPersonaDescription;

  /// Opt-in only: author notes are never injected unless the user enables this.
  final bool injectCreatorNotes;

  final bool writeScenarioToWorldSetting;
  final String cardSystemPromptMode;
}

Future<CardImportDecision?> showCardPreviewSheet(
  BuildContext context, {
  required ImportedCard item,
  required List<World> worlds,
  String? preferredWorldId,
}) {
  return showModalBottomSheet<CardImportDecision>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: _CardPreviewSheet(
        item: item,
        worlds: worlds,
        preferredWorldId: preferredWorldId,
      ),
    ),
  );
}

class _CardPreviewSheet extends ConsumerStatefulWidget {
  const _CardPreviewSheet({
    required this.item,
    required this.worlds,
    this.preferredWorldId,
  });

  final ImportedCard item;
  final List<World> worlds;
  final String? preferredWorldId;

  @override
  ConsumerState<_CardPreviewSheet> createState() => _CardPreviewSheetState();
}

class _CardPreviewSheetState extends ConsumerState<_CardPreviewSheet> {
  late bool _useAlternates;
  bool _importBook = true;
  String? _worldId;
  bool _injectCreatorNotes = false;
  bool _writeScenarioToSetting = false;
  String _cardSystemPromptMode = 'mergeWithMain';
  String _personaChoice = 'new';
  late final TextEditingController _personaNameController;
  late final TextEditingController _personaDescController;

  @override
  void initState() {
    super.initState();
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final CharacterCard card = widget.item.card;
    _useAlternates = card.alternateGreetings.any((String g) => g.trim().isNotEmpty);
    final String? preferred = widget.preferredWorldId;
    if (preferred != null && widget.worlds.any((World w) => w.id == preferred)) {
      _worldId = preferred;
    }
    _personaNameController = TextEditingController(text: s['importM3.defaultPersonaName']);
    _personaDescController = TextEditingController(text: '');
    final List<Persona> pool = _personaPool(runtime);
    _personaChoice = pool.isEmpty ? 'new' : 'existing:${pool.first.id}';
  }

  @override
  void dispose() {
    _personaNameController.dispose();
    _personaDescController.dispose();
    super.dispose();
  }

  List<Persona> _personaPool(AppRuntime runtime) {
    if (_worldId != null) return runtime.worlds.personas(_worldId!);
    final List<Persona> all = <Persona>[];
    for (final World w in widget.worlds) {
      all.addAll(runtime.worlds.personas(w.id));
    }
    return all;
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final CharacterCard card = widget.item.card;
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final List<String> alternates =
        card.alternateGreetings.where((String g) => g.trim().isNotEmpty).toList();
    final int bookCount = card.embeddedBook?.entries.length ?? 0;
    final String description = card.description.trim();
    final String firstMessage = card.firstMessage.trim();

    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.88,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
            child: Text(s['import.previewTitle'], style: theme.textTheme.titleLarge),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  _Header(item: widget.item, strings: s),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: <Widget>[
                      Chip(
                        avatar: const Icon(Icons.verified_outlined, size: 16),
                        label: Text(s.t('import.spec', <String, Object?>{
                          'v': '${card.specVersion}',
                        })),
                      ),
                      if (alternates.isNotEmpty)
                        Chip(
                          avatar: const Icon(Icons.swap_horiz, size: 16),
                          label: Text(s.t('import.altCount', <String, Object?>{
                            'n': '${alternates.length}',
                          })),
                        ),
                      if (bookCount > 0)
                        Chip(
                          avatar: const Icon(Icons.menu_book_outlined, size: 16),
                          label: Text(s.t('import.bookCount', <String, Object?>{
                            'n': '$bookCount',
                          })),
                        ),
                    ],
                  ),
                  if (card.tags.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(
                      s.t('import.tags', <String, Object?>{
                        'tags': card.tags.take(8).join(' · '),
                      }),
                      style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                  if (card.aliases.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 4),
                    Text(
                      s.t('import.aliases', <String, Object?>{
                        'names': card.aliases.take(6).join(' · '),
                      }),
                      style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                  if (card.worldBookName != null || card.groupOnlyGreetings.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 4),
                    Text(
                      <String>[
                        if (card.worldBookName != null)
                          s.t('import.worldBookName', <String, Object?>{
                            'name': card.worldBookName!,
                          }),
                        if (card.groupOnlyGreetings.isNotEmpty)
                          s.t('import.groupGreetings', <String, Object?>{
                            'n': '${card.groupOnlyGreetings.length}',
                          }),
                      ].join(' · '),
                      style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                  if (description.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 16),
                    Text(s['import.description'], style: theme.textTheme.titleSmall),
                    const SizedBox(height: 4),
                    Text(
                      description,
                      maxLines: 6,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ],
                  if (card.personality.trim().isNotEmpty) ...<Widget>[
                    const SizedBox(height: 12),
                    Text(s['card.personality'], style: theme.textTheme.titleSmall),
                    Text(
                      card.personality,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  if (card.scenario.trim().isNotEmpty) ...<Widget>[
                    const SizedBox(height: 12),
                    Text(s['card.scenario'], style: theme.textTheme.titleSmall),
                    Text(
                      card.scenario,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  if (card.creatorNotes.trim().isNotEmpty) ...<Widget>[
                    const SizedBox(height: 12),
                    Text(s['card.creatorNotes'], style: theme.textTheme.titleSmall),
                    Text(
                      card.creatorNotes,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  if (card.systemPrompt.trim().isNotEmpty ||
                      card.postHistoryInstructions.trim().isNotEmpty ||
                      (card.depthPrompt?['prompt']?.toString().trim().isNotEmpty ??
                          false)) ...<Widget>[
                    const SizedBox(height: 12),
                    Text(s['import.promptFields'], style: theme.textTheme.labelMedium),
                  ],
                  if (firstMessage.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 16),
                    Text(s['import.firstMessage'], style: theme.textTheme.titleSmall),
                    const SizedBox(height: 4),
                    Text(
                      firstMessage,
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                  if (alternates.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 8),
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      value: _useAlternates,
                      onChanged: (bool? v) => setState(() => _useAlternates = v ?? false),
                      title: Text(s['import.useAlternates'], style: theme.textTheme.bodyMedium),
                      controlAffinity: ListTileControlAffinity.leading,
                    ),
                  ],
                  if (bookCount > 0)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      value: _importBook,
                      onChanged: (bool? v) => setState(() => _importBook = v ?? false),
                      title: Text(s['import.importBook'], style: theme.textTheme.bodyMedium),
                      controlAffinity: ListTileControlAffinity.leading,
                    ),
                  const SizedBox(height: 16),
                  Text(s['importM3.fieldMappingTitle'], style: theme.textTheme.titleSmall),
                  const SizedBox(height: 8),
                  _MappingLine(
                    label: 'description → charDescription',
                    detail: s['importM3.mapToCardDescription'],
                    preview: card.description,
                  ),
                  _MappingLine(
                    label: 'personality → charPersonality',
                    detail: s['importM3.mapToPersonality'],
                    preview: card.personality,
                  ),
                  _MappingLine(
                    label: 'scenario → scenario',
                    detail: s['importM3.mapToScenario'],
                    preview: card.scenario,
                  ),
                  _MappingLine(
                    label: 'mes_example → dialogueExamples',
                    detail: s.t('importM3.mapToMesExample', <String, Object?>{
                      'blocks': '${_exampleBlockCount(card.messageExample)}',
                      'chars': '${card.messageExample.length}',
                    }),
                    preview: card.messageExample,
                  ),
                  _MappingLine(
                    label: 'system_prompt / post_history_instructions',
                    detail: s['importM3.mapToCardPrompts'],
                    preview: card.systemPrompt.isNotEmpty
                        ? card.systemPrompt
                        : card.postHistoryInstructions,
                  ),
                  if (card.depthPrompt != null)
                    _MappingLine(
                      label: 'extensions.depth_prompt → @depth',
                      detail: s.t('importM3.mapToDepthPrompt', <String, Object?>{
                        'depth': '${card.depthPrompt!['depth'] ?? 4}',
                        'role': '${card.depthPrompt!['role'] ?? 'system'}',
                      }),
                      preview: '${card.depthPrompt!['prompt'] ?? ''}',
                    ),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: InputDecorator(
                      decoration: InputDecoration(
                        isDense: true,
                        labelText: s['settings.cardSystemPromptMode'],
                      ),
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<String>(
                          isExpanded: true,
                          value: _cardSystemPromptMode,
                          items: <DropdownMenuItem<String>>[
                            DropdownMenuItem<String>(
                              value: 'mergeWithMain',
                              child: Text(s['settings.cardSystemPromptMode.merge']),
                            ),
                            DropdownMenuItem<String>(
                              value: 'replaceMain',
                              child: Text(s['settings.cardSystemPromptMode.replace']),
                            ),
                          ],
                          onChanged: (String? v) {
                            if (v != null) setState(() => _cardSystemPromptMode = v);
                          },
                        ),
                      ),
                    ),
                  ),
                  if (card.creatorNotes.trim().isNotEmpty) ...<Widget>[
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      value: _injectCreatorNotes,
                      onChanged: (bool? v) => setState(() => _injectCreatorNotes = v ?? false),
                      title:
                          Text(s['importM3.injectCreatorNotes'], style: theme.textTheme.bodyMedium),
                      subtitle: Text(s['importM3.injectCreatorNotesHint']),
                      controlAffinity: ListTileControlAffinity.leading,
                    ),
                  ],
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    value: _writeScenarioToSetting,
                    onChanged: (bool? v) => setState(() => _writeScenarioToSetting = v ?? false),
                    title:
                        Text(s['importM3.writeScenarioToWorld'], style: theme.textTheme.bodyMedium),
                    subtitle: Text(s['importM3.writeScenarioToWorldHint']),
                    controlAffinity: ListTileControlAffinity.leading,
                  ),
                  const Divider(height: 16),
                  Text(s['importM3.bindPersonaTitle'], style: theme.textTheme.titleSmall),
                  const SizedBox(height: 8),
                  InputDecorator(
                    decoration: InputDecoration(
                      labelText: s['importM3.bindPersonaLabel'],
                      helperText: s['importM3.bindPersonaHint'],
                    ),
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<String>(
                        isExpanded: true,
                        value: _personaChoice,
                        items: <DropdownMenuItem<String>>[
                          DropdownMenuItem<String>(
                            value: 'new',
                            child: Text(s['importM3.newCleanPersonaOption'],
                                overflow: TextOverflow.ellipsis),
                          ),
                          for (final Persona p in _personaPool(ref.read(runtimeProvider)))
                            DropdownMenuItem<String>(
                              value: 'existing:${p.id}',
                              child: Text('${p.name} · ${_worldTitleOf(p.worldId)}',
                                  overflow: TextOverflow.ellipsis),
                            ),
                        ],
                        onChanged: (String? value) =>
                            setState(() => _personaChoice = value ?? 'new'),
                      ),
                    ),
                  ),
                  if (_personaChoice == 'new') ...<Widget>[
                    const SizedBox(height: 8),
                    TextField(
                      controller: _personaNameController,
                      decoration: InputDecoration(
                        labelText: s['importM3.newPersonaNameLabel'],
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _personaDescController,
                      minLines: 2,
                      maxLines: 4,
                      decoration: InputDecoration(
                        labelText: s['importM3.newPersonaDescLabel'],
                        hintText: s['importM3.newPersonaDescHint'],
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  Text(s['import.landing'], style: theme.textTheme.titleSmall),
                  const SizedBox(height: 4),
                  _LandingOption(
                    selected: _worldId == null,
                    label: s['import.landingNew'],
                    onTap: () => setState(() => _worldId = null),
                  ),
                  _LandingOption(
                    selected: _worldId != null,
                    label: s['import.landingExisting'],
                    onTap: widget.worlds.isEmpty
                        ? null
                        : () => setState(() => _worldId = widget.worlds.first.id),
                  ),
                  if (widget.worlds.isEmpty)
                    Padding(
                      padding: const EdgeInsets.only(left: 16),
                      child: Text(
                        s['import.noWorlds'],
                        style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    )
                  else if (_worldId != null)
                    Padding(
                      padding: const EdgeInsets.only(left: 16, right: 4),
                      child: InputDecorator(
                        decoration: InputDecoration(labelText: s['import.worldPicker']),
                        child: DropdownButtonHideUnderline(
                          child: DropdownButton<String>(
                            isExpanded: true,
                            value: _worldId,
                            items: <DropdownMenuItem<String>>[
                              for (final World world in widget.worlds)
                                DropdownMenuItem<String>(
                                  value: world.id,
                                  child: Text(world.title, overflow: TextOverflow.ellipsis),
                                ),
                            ],
                            onChanged: (String? id) => setState(() {
                              _worldId = id;
                              final List<Persona> pool = _personaPool(ref.read(runtimeProvider));
                              _personaChoice = pool.isEmpty ? 'new' : 'existing:${pool.first.id}';
                            }),
                          ),
                        ),
                      ),
                    ),
                  const SizedBox(height: 8),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
            child: Row(
              children: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(s['common.cancel']),
                ),
                const Spacer(),
                FilledButton.icon(
                  onPressed: () => Navigator.of(context).pop(
                    CardImportDecision(
                      useAlternateGreetings: _useAlternates,
                      importEmbeddedBook: _importBook,
                      worldId: _worldId,
                      existingPersonaId: _personaChoice.startsWith('existing:')
                          ? _personaChoice.substring('existing:'.length)
                          : null,
                      newPersonaName: _personaNameController.text.trim(),
                      newPersonaDescription: _personaDescController.text,
                      injectCreatorNotes: _injectCreatorNotes,
                      writeScenarioToWorldSetting: _writeScenarioToSetting,
                      cardSystemPromptMode: _cardSystemPromptMode,
                    ),
                  ),
                  icon: const Icon(Icons.download_outlined, size: 18),
                  label: Text(s['import.action']),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _worldTitleOf(String worldId) {
    for (final World w in widget.worlds) {
      if (w.id == worldId) return w.title;
    }
    return '';
  }

  static int _exampleBlockCount(String raw) {
    if (raw.trim().isEmpty) return 0;
    final int n = raw
        .split(RegExp(r'<START>', caseSensitive: false))
        .where((String e) => e.trim().isNotEmpty)
        .length;
    return n == 0 ? 1 : n;
  }
}

class _MappingLine extends StatelessWidget {
  const _MappingLine({
    required this.label,
    required this.detail,
    required this.preview,
  });

  final String label;
  final String detail;
  final String preview;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(label, style: theme.textTheme.labelMedium),
          Text(detail,
              style:
                  theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          if (preview.trim().isNotEmpty)
            Text(
              preview.replaceAll('\n', ' ').trim(),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall,
            ),
        ],
      ),
    );
  }
}

/// One selectable landing row. Plain [ListTile] + icon instead of [Radio] so the
/// sheet keeps working regardless of the Radio API generation.
class _LandingOption extends StatelessWidget {
  const _LandingOption({
    required this.selected,
    required this.label,
    required this.onTap,
  });

  final bool selected;
  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return ListTile(
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
      onTap: onTap,
      leading: Icon(
        selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
        size: 20,
        color: onTap == null ? scheme.onSurfaceVariant : scheme.primary,
      ),
      title: Text(label, style: Theme.of(context).textTheme.bodyMedium),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.item, required this.strings});

  final ImportedCard item;
  final AppStrings strings;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final CharacterCard card = item.card;
    final Uint8List? bytes = item.pngBytes;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: SizedBox(
            width: 96,
            height: 96,
            child: bytes == null
                ? ArtBox(seed: item.displayName, label: item.displayName)
                : Image.memory(
                    bytes,
                    fit: BoxFit.cover,
                    errorBuilder: (BuildContext context, Object error, StackTrace? stack) =>
                        ArtBox(seed: item.displayName, label: item.displayName),
                  ),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                item.displayName,
                style: theme.textTheme.titleMedium,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              if (card.creator != null && card.creator!.trim().isNotEmpty)
                Text(
                  card.creator!.trim(),
                  style: theme.textTheme.labelSmall
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              if (bytes == null) ...<Widget>[
                const SizedBox(height: 6),
                Text(
                  strings['import.avatarPlaceholder'],
                  style: theme.textTheme.labelSmall
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
