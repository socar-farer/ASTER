// Import SillyTavern character cards (PNG or JSON) into worlds and stories.
//
// The wizard is a thin shell around `lib/core/tavern`: parsing, field mapping
// and file layout live in this file, while the parsers stay pure. Nothing is
// written until the user confirms a card in the preview sheet, so a bad file
// can never leave half a world behind.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../app/providers.dart';
import '../../core/domain/asset.dart';
import '../../core/domain/story.dart';
import '../../core/domain/story_state.dart';
import '../../core/domain/world.dart';
import '../../core/failures.dart';
import '../../core/logger.dart' show redact;
import '../../core/services/app_runtime.dart';
import '../../core/tavern/character_card.dart';
import '../../core/tavern/world_info.dart';
import '../../l10n/strings.dart';
import '../art/art.dart' hide ArtAsset;
import 'card_preview_sheet.dart';
import 'world_info_import.dart' show writeLoreEntries;

/// Opens the tavern-asset wizard.
///
/// [worldId] pre-selects the landing world, which is what "import a card into
/// this world" from a world screen wants.
Future<void> openImportWizard(BuildContext context, {String? worldId}) async {
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (BuildContext context) => ImportWizardPage(worldId: worldId),
    ),
  );
}

class ImportWizardPage extends ConsumerStatefulWidget {
  const ImportWizardPage({super.key, this.worldId});

  final String? worldId;

  @override
  ConsumerState<ImportWizardPage> createState() => _ImportWizardPageState();
}

class _ImportWizardPageState extends ConsumerState<ImportWizardPage> {
  final List<ImportedCard> _ready = <ImportedCard>[];
  final List<_FailedCard> _failed = <_FailedCard>[];
  bool _busy = false;
  int _imported = 0;
  String? _error;

  /// Newly imported Tavern card stories start in Tavern compatibility mode;
  /// the user can switch before importing (manual Aster worlds keep their own).
  PromptMode _promptMode = PromptMode.tavernCompat;

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final List<World> worlds = ref.read(runtimeProvider).worlds.list(limit: 200);

    return Scaffold(
      appBar: AppBar(
        title: Text(s['import.title']),
        actions: <Widget>[
          if (_imported > 0)
            TextButton.icon(
              onPressed: _finish,
              icon: const Icon(Icons.check, size: 18),
              label: Text(s['import.finish']),
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: <Widget>[
          Text(
            s['import.subtitle'],
            style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: FilledButton.tonalIcon(
                  onPressed: _busy ? null : () => _pick(png: true),
                  icon: const Icon(Icons.image_outlined, size: 18),
                  label: Text(s['import.pickPng']),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FilledButton.tonalIcon(
                  onPressed: _busy ? null : () => _pick(png: false),
                  icon: const Icon(Icons.data_object, size: 18),
                  label: Text(s['import.pickJson']),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            s['import.pickHint'],
            style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<PromptMode>(
            initialValue: _promptMode,
            decoration: InputDecoration(
              labelText: s['settings.promptMode'],
              helperText: s['import.promptModeHint'],
            ),
            items: <DropdownMenuItem<PromptMode>>[
              DropdownMenuItem<PromptMode>(
                value: PromptMode.tavernCompat,
                child: Text(s['settings.promptMode.tavernCompat']),
              ),
              DropdownMenuItem<PromptMode>(
                value: PromptMode.asterEnhanced,
                child: Text(s['settings.promptMode.asterEnhanced']),
              ),
            ],
            onChanged: (PromptMode? value) {
              if (value != null) setState(() => _promptMode = value);
            },
          ),
          if (_busy) ...<Widget>[
            const SizedBox(height: 16),
            Row(
              children: <Widget>[
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 10),
                Text(s['import.busy'], style: theme.textTheme.labelMedium),
              ],
            ),
          ],
          if (_error != null) ...<Widget>[
            const SizedBox(height: 12),
            Text(_error!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
          ],
          if (_ready.isEmpty && _failed.isEmpty && !_busy) ...<Widget>[
            const SizedBox(height: 32),
            Center(
              child: Text(
                s['import.empty'],
                style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
          ],
          if (_ready.isNotEmpty) ...<Widget>[
            const SizedBox(height: 20),
            _SectionHeader(
              title: s.t('import.ready', <String, Object?>{'n': '${_ready.length}'}),
            ),
            for (final ImportedCard item in _ready)
              _ReadyCardTile(
                item: item,
                strings: s,
                onPreview: () => _preview(item, worlds),
              ),
          ],
          if (_failed.isNotEmpty) ...<Widget>[
            const SizedBox(height: 20),
            _SectionHeader(
              title: s.t('import.failed', <String, Object?>{'n': '${_failed.length}'}),
            ),
            for (final _FailedCard item in List<_FailedCard>.of(_failed))
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                leading: Icon(Icons.error_outline, color: scheme.error),
                title: Text(item.fileName, style: theme.textTheme.bodyMedium),
                subtitle: Text(
                  redact(item.message),
                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.error),
                ),
                trailing: TextButton(
                  onPressed: () => setState(() => _failed.remove(item)),
                  child: Text(s['import.skip']),
                ),
              ),
          ],
        ],
      ),
    );
  }

  Future<void> _pick({required bool png}) async {
    final AppStrings s = ref.read(stringsProvider);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final FilePickerResult? result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: <String>[png ? 'png' : 'json'],
        allowMultiple: true,
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;
      for (final PlatformFile file in result.files) {
        await _parseOne(file, png: png, s: s);
      }
    } on Object catch (e) {
      if (mounted) {
        setState(() => _error = s.t('import.error', <String, Object?>{'message': redact('$e')}));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _parseOne(PlatformFile file, {required bool png, required AppStrings s}) async {
    Uint8List? bytes = file.bytes;
    if (bytes == null && file.path != null) {
      try {
        bytes = await File(file.path!).readAsBytes();
      } on FileSystemException catch (e) {
        _fail(file.name, e.message);
        return;
      }
    }
    if (bytes == null) {
      _fail(file.name, s['import.empty']);
      return;
    }

    final List<String> warnings = <String>[];
    try {
      if (png) {
        final CharacterCard card = parseCharacterCardPng(bytes, warnings: warnings);
        if (!mounted) return;
        setState(() => _ready.add(ImportedCard(fileName: file.name, card: card, pngBytes: bytes)));
      } else {
        final String text = utf8.decode(bytes, allowMalformed: true);
        final CharacterCard? card = parseCharacterCardJson(text, warnings: warnings);
        if (card == null) {
          _fail(file.name, s['import.notCard']);
          return;
        }
        if (!mounted) return;
        setState(() => _ready.add(ImportedCard(fileName: file.name, card: card)));
      }
    } on TavernParseException catch (e) {
      _fail(file.name, e.message);
    } on Object catch (e) {
      _fail(file.name, '$e');
    }
  }

  void _fail(String fileName, String message) {
    if (!mounted) return;
    setState(() => _failed.add(_FailedCard(fileName: fileName, message: message)));
  }

  Future<void> _preview(ImportedCard item, List<World> worlds) async {
    final CardImportDecision? decision = await showCardPreviewSheet(
      context,
      item: item,
      worlds: worlds,
      preferredWorldId: widget.worldId,
    );
    if (decision == null || !mounted) return;
    final AppStrings s = ref.read(stringsProvider);
    try {
      final _ImportOutcome outcome = await _apply(item, decision, s);
      if (!mounted) return;
      setState(() {
        _ready.remove(item);
        _imported++;
      });
      invalidateData(ref);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('import.one', <String, Object?>{'name': item.displayName}))),
      );
      if (outcome.storyTitle != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              s.t('import.storyMade', <String, Object?>{'name': outcome.storyTitle!}),
            ),
          ),
        );
      }
      if (outcome.loreCount > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              s.t('import.loreCount', <String, Object?>{'n': '${outcome.loreCount}'}),
            ),
          ),
        );
      }
      if (_ready.isEmpty && _failed.isEmpty) _finish();
    } on AppException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = s.t('import.error', <String, Object?>{'message': redact(e.message)});
      });
    }
  }

  void _finish() {
    final AppStrings s = ref.read(stringsProvider);
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    final NavigatorState navigator = Navigator.of(context);
    messenger.showSnackBar(
      SnackBar(
        content: Text(s.t('import.done', <String, Object?>{'n': '$_imported'})),
        action: SnackBarAction(
          label: s['import.toHome'],
          onPressed: () => navigator.popUntil((Route<dynamic> route) => route.isFirst),
        ),
      ),
    );
    navigator.popUntil((Route<dynamic> route) => route.isFirst);
  }

  // ------------------------------------------------------------- write path

  Future<_ImportOutcome> _apply(
    ImportedCard item,
    CardImportDecision decision,
    AppStrings s,
  ) async {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final DateTime now = runtime.clock.nowUtc();
    final CharacterCard card = item.card;
    final String name = item.displayName;

    final String? avatarPath = await _writeAvatar(runtime, item, now);

    String worldId;
    String? storyTitle;
    String personaId;
    final Persona? sourcePersona = decision.existingPersonaId == null
        ? null
        : runtime.worlds.personaById(decision.existingPersonaId!);

    Persona writeResolvedPersona(String targetWorldId) {
      if (sourcePersona != null && sourcePersona.worldId == targetWorldId) {
        return sourcePersona;
      }
      final Persona created = Persona(
        id: runtime.newId(),
        worldId: targetWorldId,
        // Never copy card.description into the player persona by default.
        name: sourcePersona?.name.trim().isNotEmpty == true
            ? sourcePersona!.name
            : (decision.newPersonaName.trim().isNotEmpty
                ? decision.newPersonaName.trim()
                : s['importM3.defaultPersonaName']),
        description:
            sourcePersona != null ? sourcePersona.description : decision.newPersonaDescription,
        appearance: sourcePersona?.appearance ?? '',
        speechStyle: sourcePersona?.speechStyle ?? '',
        pronouns: sourcePersona?.pronouns ?? '',
      );
      runtime.worlds.upsertPersona(created);
      return created;
    }

    if (decision.worldId != null) {
      worldId = decision.worldId!;
      personaId = writeResolvedPersona(worldId).id;
      if (decision.writeScenarioToWorldSetting && card.scenario.trim().isNotEmpty) {
        final World? targetWorld = runtime.worlds.byId(worldId);
        if (targetWorld != null) {
          runtime.worlds.upsert(targetWorld.copyWith(setting: card.scenario.trim()));
        }
      }
    } else {
      worldId = runtime.newId();
      runtime.worlds.upsert(
        World(
          id: worldId,
          title: name,
          premise: _excerpt(card.description.isNotEmpty ? card.description : card.scenario, 200),
          setting: decision.writeScenarioToWorldSetting ? _excerpt(card.scenario, 400) : '',
          rules: '',
          tone: '',
          createdAt: now,
          updatedAt: now,
          extra: <String, Object?>{'importedFrom': item.fileName},
        ),
      );
      personaId = writeResolvedPersona(worldId).id;
    }

    final List<Character> cast = runtime.worlds.characters(worldId, includeArchived: true);
    final String characterId = runtime.newId();
    final Map<Object?, Object?> aster =
        card.extra['aster'] is Map ? card.extra['aster']! as Map : const <Object?, Object?>{};
    String asterString(String key) {
      final Object? value = aster[key];
      return value is String ? value.trim() : '';
    }

    List<String> asterList(String key) {
      final Object? value = aster[key];
      if (value is! List) return const <String>[];
      return value
          .map((Object? e) => e?.toString().trim() ?? '')
          .where((String e) => e.isNotEmpty)
          .toList(growable: false);
    }

    final String asterSpeech = asterString('speechStyle');
    final String asterBackground = asterString('background');
    final String asterRole = asterString('role');
    final String asterAppearance = asterString('appearance');
    final String asterIdentity = asterString('identityId');
    final int? asterTheme =
        aster['themeColor'] is num ? (aster['themeColor']! as num).toInt() : null;
    final int importance = aster['importance'] is num
        ? (aster['importance']! as num).toInt().clamp(1, 5)
        : cardImportance(card);
    final List<String> asterExamples = asterList('speechExamples');
    final List<String> aliases = <String>{
      ...card.aliases.map((String e) => e.trim()),
      ...asterList('aliases'),
    }.where((String a) => a.isNotEmpty && a != name).toList(growable: false);
    runtime.worlds.upsertCharacter(
      Character(
        id: characterId,
        worldId: worldId,
        name: name,
        role: asterRole,
        persona: card.description.trim(),
        // Personality and creator_notes have their own fields now; never stuff
        // them into speechStyle / background where Aster would inject them.
        speechStyle: asterSpeech,
        appearance: asterAppearance,
        background: asterBackground,
        goals: asterList('goals'),
        forbidden: asterList('forbidden'),
        avatarPath: avatarPath,
        sortOrder: cast.length + 1,
        importance: importance,
        aliases: aliases,
        themeColor: asterTheme,
        identityId: asterIdentity.isEmpty ? null : asterIdentity,
        speechExamples:
            asterExamples.isNotEmpty ? asterExamples : splitSpeechExamples(card.messageExample),
        cardJson: card.raw,
        extra: <String, Object?>{
          'injectCreatorNotes': decision.injectCreatorNotes,
          if (card.nickname != null) 'nickname': card.nickname,
          if (card.talkativeness != null) 'talkativeness': card.talkativeness,
          if (card.fav) 'fav': true,
          if (card.groupOnlyGreetings.isNotEmpty) 'groupOnlyGreetings': card.groupOnlyGreetings,
          if (card.worldBookName != null) 'worldBookName': card.worldBookName,
          if (card.depthPrompt != null) 'depthPrompt': card.depthPrompt,
          if (card.aliases.isNotEmpty) 'aliases': card.aliases,
          if (card.creatorNotes.trim().isNotEmpty) 'creatorNotes': card.creatorNotes.trim(),
          if (card.systemPrompt.trim().isNotEmpty) 'systemPrompt': card.systemPrompt.trim(),
          if (card.postHistoryInstructions.trim().isNotEmpty)
            'postHistoryInstructions': card.postHistoryInstructions.trim(),
          if ((card.creator ?? '').trim().isNotEmpty) 'creator': card.creator!.trim(),
          if ((card.characterVersion ?? '').trim().isNotEmpty)
            'characterVersion': card.characterVersion!.trim(),
          if (card.tags.isNotEmpty) 'tags': card.tags,
          // Fields the app has no first-class column for are kept verbatim so
          // the card detail page and the export can round-trip them.
          if (card.scenario.trim().isNotEmpty) 'scenario': card.scenario.trim(),
          if (card.description.trim().isNotEmpty) 'cardDescription': card.description.trim(),
          if (card.personality.trim().isNotEmpty) 'cardPersonality': card.personality.trim(),
          if (card.messageExample.isNotEmpty) 'messageExample': card.messageExample,
          if (card.firstMessage.trim().isNotEmpty) 'firstMessage': card.firstMessage.trim(),
          if (card.alternateGreetings.isNotEmpty) 'alternateGreetings': card.alternateGreetings,
          if (card.createDate != null) 'createDate': card.createDate,
          if (card.raw.isNotEmpty) 'cardRaw': card.raw,
          'specVersion': card.specVersion,
          'sourceFile': item.fileName,
          'importedAt': now.toIso8601String(),
          if (aster['aiIntake'] is Map) 'aiIntake': aster['aiIntake'],
          if (card.extra.isNotEmpty) 'tavern': card.extra,
        },
      ),
    );

    // Index the portrait so the character-reference generator can pick it from
    // the unified library; without this row the avatar is a bare path.
    if (avatarPath != null) {
      final File file = File(avatarPath);
      runtime.art.insert(ArtAsset(
        id: runtime.newId(),
        localPath: avatarPath,
        createdAt: now,
        worldId: worldId,
        characterId: characterId,
        contentHash: '',
        mime: 'image/png',
        width: 0,
        height: 0,
        byteSize: file.existsSync() ? file.lengthSync() : 0,
        source: ArtSource.imported,
        prompt: name,
        tags: const <String>['card-avatar'],
        updatedAt: now,
      ));
    }

    final List<TavernLoreEntry> book = decision.importEmbeddedBook
        ? (card.embeddedBook?.entries ?? const <TavernLoreEntry>[])
        : const <TavernLoreEntry>[];
    final int lore = book.isEmpty
        ? 0
        : writeLoreEntries(
            runtime,
            worldId: worldId,
            entries: book,
            characterId: characterId,
          ).written;

    // Keep existing-world imports character-only (historical wizard contract);
    // new-world card imports create a story anchored to the imported character.
    if (decision.worldId == null) {
      storyTitle = _createStory(
        runtime: runtime,
        worldId: worldId,
        personaId: personaId,
        card: card,
        title: name,
        useAlternates: decision.useAlternateGreetings,
        now: now,
        fileName: item.fileName,
        promptMode: _promptMode,
        characterId: characterId,
        cardSystemPromptMode: decision.cardSystemPromptMode,
      );
    }

    return _ImportOutcome(storyTitle: storyTitle, loreCount: lore);
  }

  /// Runs the exact import write path with an already-decided preview choice
  /// (used by integration tests without mocking platform FilePicker channels).
  Future<({String? storyTitle, int loreCount})> applyImportForTesting(
    ImportedCard item,
    CardImportDecision decision,
  ) async {
    final AppStrings s = ref.read(stringsProvider);
    final _ImportOutcome out = await _apply(item, decision, s);
    return (storyTitle: out.storyTitle, loreCount: out.loreCount);
  }

  String? _createStory({
    required AppRuntime runtime,
    required String worldId,
    required String personaId,
    required CharacterCard card,
    required String title,
    required bool useAlternates,
    required DateTime now,
    required String fileName,
    required PromptMode promptMode,
    required String characterId,
    required String cardSystemPromptMode,
  }) {
    final List<String> greetings = <String>[];
    void addGreeting(String raw) {
      final String text = raw.trim();
      if (text.isEmpty || greetings.contains(text) || greetings.length >= 8) return;
      greetings.add(text);
    }

    addGreeting(card.firstMessage);
    if (useAlternates) {
      for (final String alternate in card.alternateGreetings) {
        addGreeting(alternate);
      }
      for (final String groupGreeting in card.groupOnlyGreetings) {
        addGreeting(groupGreeting);
      }
    }

    final String storyId = runtime.newId();
    final String branchId = runtime.newId();
    final String synopsis = _excerpt(
      card.firstMessage.isNotEmpty ? card.firstMessage : card.description,
      220,
    );
    runtime.stories.create(
      Story(
        id: storyId,
        worldId: worldId,
        title: title,
        personaId: personaId,
        synopsis: synopsis,
        activeBranchId: branchId,
        settings: StorySettings(
          greetings: greetings,
          promptMode: promptMode,
          primaryCharacterId: characterId,
          cardSystemPromptMode: cardSystemPromptMode,
        ),
        createdAt: now,
        updatedAt: now,
      ),
      Branch(
        id: branchId,
        storyId: storyId,
        name: 'Main',
        isMain: true,
        createdAt: now,
      ),
    );
    runtime.states.insertSnapshot(
      id: runtime.newId(),
      storyId: storyId,
      branchId: branchId,
      version: 0,
      seq: 0,
      state: StoryState.empty(),
      reason: 'import',
      createdAt: now,
    );
    return title;
  }

  Future<String?> _writeAvatar(AppRuntime runtime, ImportedCard item, DateTime now) async {
    final Uint8List? bytes = item.pngBytes;
    if (bytes == null) {
      // JSON cards exported by Aster carry the original avatar path; reuse it
      // when the file still exists on this device instead of dropping it.
      final Object? aster = item.card.extra['aster'];
      final Object? path = aster is Map ? aster['avatarPath'] : null;
      if (path is String && path.trim().isNotEmpty && File(path).existsSync()) {
        return path;
      }
      return null;
    }
    try {
      final Directory docs = await getApplicationDocumentsDirectory();
      final Directory dir = Directory(runtime.imageDir(docs.path));
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final String safeName =
          item.displayName.replaceAll(RegExp(r'[^A-Za-z0-9_\u4e00-\u9fa5-]+'), '_');
      final String path = p.join(dir.path, 'card_${safeName}_${runtime.newId()}.png');
      await File(path).writeAsBytes(bytes, flush: true);
      return path;
    } on FileSystemException catch (e) {
      throw AppException(FailureKind.storage, 'avatar: ${e.message}', cause: e);
    }
  }

  String _excerpt(String text, int max) {
    final String flat = text.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (flat.length <= max) return flat;
    return '${flat.substring(0, max)}…';
  }
}

class _ReadyCardTile extends StatelessWidget {
  const _ReadyCardTile({
    required this.item,
    required this.strings,
    required this.onPreview,
  });

  final ImportedCard item;
  final AppStrings strings;
  final VoidCallback onPreview;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final CharacterCard card = item.card;
    final int alternates = card.alternateGreetings.where((String g) => g.trim().isNotEmpty).length;
    final int book = card.embeddedBook?.entries.length ?? 0;
    final List<String> facts = <String>[
      'v${card.specVersion}',
      if (alternates > 0) strings.t('import.altCount', <String, Object?>{'n': '$alternates'}),
      if (book > 0) strings.t('import.bookCount', <String, Object?>{'n': '$book'}),
    ];

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        contentPadding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
        leading: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: SizedBox(
            width: 52,
            height: 52,
            child: item.pngBytes == null
                ? ArtBox(seed: item.displayName, label: item.displayName)
                : Image.memory(
                    item.pngBytes!,
                    fit: BoxFit.cover,
                    errorBuilder: (BuildContext context, Object error, StackTrace? stack) =>
                        ArtBox(seed: item.displayName, label: item.displayName),
                  ),
          ),
        ),
        title: Text(item.displayName, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          facts.join(' · '),
          style: theme.textTheme.labelSmall,
        ),
        trailing: TextButton(
          onPressed: onPreview,
          child: Text(strings['import.previewAction']),
        ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Text(title, style: Theme.of(context).textTheme.titleSmall),
    );
  }
}

class _FailedCard {
  const _FailedCard({required this.fileName, required this.message});

  final String fileName;
  final String message;
}

class _ImportOutcome {
  const _ImportOutcome({this.storyTitle, this.loreCount = 0});

  final String? storyTitle;
  final int loreCount;
}
