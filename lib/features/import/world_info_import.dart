// World Info (lorebook) import/export, in SillyTavern's JSON dialect.
//
// Both helpers are free functions because they are triggered from menus that
// live in files this module does not own; the caller only needs a BuildContext
// and the world id.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/providers.dart';
import '../../core/domain/memory.dart';
import '../../core/domain/world.dart';
import '../../core/failures.dart';
import '../../core/logger.dart' show redact;
import '../../core/persistence/worlds_dao.dart' show WorldDao;
import '../../core/services/app_runtime.dart';
import '../../core/tavern/world_info.dart';
import '../../l10n/strings.dart';

/// Reads a SillyTavern world-info JSON file and upserts it into [worldId].
///
/// Conflicts are resolved in favour of the file (the title is the identity),
/// and the snackbar reports how many entries were written.
Future<void> importWorldInfo(BuildContext context, {required String worldId}) async {
  final ProviderContainer container = ProviderScope.containerOf(context, listen: false);
  final AppRuntime runtime = container.read(runtimeProvider);
  final AppStrings s = container.read(stringsProvider);

  FilePickerResult? picked;
  try {
    picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: <String>['json'],
      withData: true,
    );
  } on Object catch (e) {
    if (context.mounted) {
      _snack(context, s.t('import.error', <String, Object?>{'message': redact('$e')}));
    }
    return;
  }
  if (picked == null || picked.files.isEmpty) return;
  if (!context.mounted) return;

  final PlatformFile file = picked.files.single;
  Uint8List? bytes = file.bytes;
  if (bytes == null && file.path != null) {
    try {
      bytes = await File(file.path!).readAsBytes();
    } on FileSystemException catch (e) {
      if (context.mounted) {
        _snack(context, s.t('import.error', <String, Object?>{'message': redact(e.message)}));
      }
      return;
    }
  }
  if (bytes == null) {
    if (context.mounted) {
      _snack(context, s.t('wi.parseFailed', <String, Object?>{'message': file.name}));
    }
    return;
  }

  final List<String> warnings = <String>[];
  TavernWorldInfo? book;
  try {
    book = parseWorldInfoJson(utf8.decode(bytes, allowMalformed: true), warnings: warnings);
  } on Object catch (e) {
    if (context.mounted) {
      _snack(context, s.t('import.error', <String, Object?>{'message': redact('$e')}));
    }
    return;
  }
  if (book == null || book.isEmpty) {
    if (context.mounted) {
      _snack(context, s.t('wi.parseFailed', <String, Object?>{'message': file.name}));
    }
    return;
  }

  final LoreWriteResult result = writeLoreEntries(
    runtime,
    worldId: worldId,
    entries: book.entries,
  );
  container.read(dataRevisionProvider.notifier).state++;
  if (context.mounted) {
    _snack(
      context,
      s.t('wi.imported', <String, Object?>{
        'n': '${result.written}',
        'm': '${result.overwritten}',
      }),
    );
  }
}

/// Writes the world's lore out as a SillyTavern world-info file and shares it.
Future<void> exportWorldInfo(BuildContext context, {required String worldId}) async {
  final ProviderContainer container = ProviderScope.containerOf(context, listen: false);
  final AppRuntime runtime = container.read(runtimeProvider);
  final AppStrings s = container.read(stringsProvider);

  final List<LoreEntry> entries = runtime.worlds.lore(worldId, onlyEnabled: false);
  if (entries.isEmpty) {
    _snack(context, s['wi.empty']);
    return;
  }

  final World? world = runtime.worlds.byId(worldId);
  final TavernWorldInfo book = TavernWorldInfo(
    name: world?.title,
    entries: <TavernLoreEntry>[
      for (final LoreEntry entry in entries)
        TavernLoreEntry(
          keys: entry.keys,
          secondaryKeys: entry.secondaryKeys,
          content: entry.content,
          name: entry.title,
          enabled: entry.enabled,
          constant: entry.constant,
          insertionOrder: entry.insertionOrder,
          priority: entry.priority,
          probability: entry.probability,
          position: entry.position,
          depth: entry.depth,
          recursive: entry.recursive,
          selective: entry.selective,
          selectiveLogic: entry.selectiveLogic,
          caseSensitive: entry.caseSensitive,
          matchWholeWords: entry.matchWholeWords,
          useRegex: entry.useRegex,
          injectionRole: entry.injectionRole,
          budgetProtected: entry.budgetProtected,
          worldview: entry.id == WorldDao.worldviewId(worldId),
        ),
    ],
  );

  final String fileName = _fileName(world?.title ?? 'world');
  try {
    final Directory docs = await getApplicationDocumentsDirectory();
    final Directory dir = Directory(runtime.imageDir(docs.path));
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final String path = p.join(dir.path, 'worldinfo_${fileName}_${runtime.newId()}.json');
    final File out = File(path);
    await out.writeAsString(exportWorldInfoJson(book), flush: true);
    await Share.shareXFiles(<XFile>[XFile(path)], subject: p.basename(path));
    if (context.mounted) {
      _snack(context, s.t('wi.exported', <String, Object?>{'file': p.basename(path)}));
    }
  } on FileSystemException catch (e) {
    throw AppException(FailureKind.storage, 'export: ${e.message}', cause: e);
  }
}

/// How a lore import went: [written] counts every row touched, [overwritten]
/// the subset that replaced an entry already in the world.
class LoreWriteResult {
  const LoreWriteResult({required this.written, required this.overwritten});

  final int written;
  final int overwritten;
}

/// Shared lore writer: the title is the identity, so re-importing updates the
/// rows that are already there instead of duplicating them.
LoreWriteResult writeLoreEntries(
  AppRuntime runtime, {
  required String worldId,
  required List<TavernLoreEntry> entries,
  String? characterId,
  String? sourceRef,
}) {
  final Map<String, LoreEntry> byTitle = <String, LoreEntry>{
    for (final LoreEntry existing in runtime.worlds.lore(worldId, onlyEnabled: false))
      existing.title: existing,
  };
  int written = 0;
  int overwritten = 0;
  final Set<String> writtenIds = <String>{};
  for (final TavernLoreEntry entry in entries) {
    final String title = _entryTitle(entry);
    if (title.isEmpty) continue;
    final LoreEntry? previous = byTitle[title];
    if (previous != null) overwritten++;
    final String id =
        previous?.id ?? (entry.worldview ? WorldDao.worldviewId(worldId) : runtime.newId());
    writtenIds.add(id);
    runtime.worlds.upsertLore(
      LoreEntry(
        id: id,
        worldId: worldId,
        title: title,
        content: entry.content,
        keys: entry.keys,
        secondaryKeys: entry.secondaryKeys,
        priority: entry.priority,
        enabled: entry.enabled,
        constant: entry.constant,
        probability: entry.probability.clamp(0, 100),
        position: entry.position,
        depth: entry.depth,
        recursive: entry.recursive,
        storyId: previous?.storyId,
        insertionOrder: entry.insertionOrder,
        selective: entry.selective,
        selectiveLogic: entry.selectiveLogic,
        matchWholeWords: entry.matchWholeWords,
        caseSensitive: entry.caseSensitive,
        useRegex: entry.useRegex,
        injectionRole: entry.injectionRole,
        budgetProtected: entry.budgetProtected,
        characterId: characterId ?? previous?.characterId,
        sourceKind: characterId != null ? kLoreSourceCard : kLoreSourceImport,
        sourceRef: sourceRef ?? previous?.sourceRef ?? '',
      ),
    );
    written++;
  }
  // Re-importing the same card replaces the entries it generated before, but
  // never touches manual entries or entries owned by another import batch.
  if (characterId != null && sourceRef != null && sourceRef.isNotEmpty) {
    for (final LoreEntry existing in runtime.worlds.loreOfCharacter(characterId)) {
      if (existing.sourceKind != kLoreSourceCard) continue;
      if (existing.sourceRef != sourceRef) continue;
      if (writtenIds.contains(existing.id)) continue;
      runtime.worlds.deleteLore(existing.id);
    }
  }
  return LoreWriteResult(written: written, overwritten: overwritten);
}

String _entryTitle(TavernLoreEntry entry) {
  final String named = (entry.name ?? '').trim();
  if (named.isNotEmpty) return named;
  final String flat = entry.content.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (flat.isEmpty) return '';
  return flat.length <= 40 ? flat : '${flat.substring(0, 40)}…';
}

String _fileName(String title) {
  final String flat = title.trim().replaceAll(RegExp(r'[^A-Za-z0-9_\u4e00-\u9fa5-]+'), '_');
  return flat.isEmpty ? 'world' : flat;
}

void _snack(BuildContext context, String message) {
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
}
