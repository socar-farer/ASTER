import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../domain/asset.dart';
import '../domain/image_task.dart';
import '../domain/memory.dart';
import '../domain/message.dart';
import '../domain/narrative.dart';
import '../domain/outline.dart';
import '../domain/story.dart';
import '../domain/story_state.dart';
import '../domain/world.dart';
import '../persistence/worlds_dao.dart' show WorldDao;
import 'app_runtime.dart';
import 'art_service.dart';

/// Restores one or more exported story bundles into the current library.
///
/// Kept out of the settings sheet so the whole re-keying path (worlds, cast,
/// shared memory, asset files, image-path remapping) can be tested without a
/// widget tree. Every story is rebuilt with fresh ids inside the caller's write
/// transaction; a throw rolls the entire import back.
class BackupRestoreService {
  BackupRestoreService(this.runtime);

  final AppRuntime runtime;

  RestoreSummary restoreStories(
    List<Map<String, Object?>> stories, {
    required String imageDir,
  }) {
    int shared = 0;
    int assets = 0;
    int missingAssets = 0;
    for (final Map<String, Object?> json in stories) {
      final _StoryRestoreResult result = _importStory(json, imageDir);
      shared += result.shared;
      assets += result.assets;
      missingAssets += result.missing;
    }
    return RestoreSummary(
      stories: stories.length,
      sharedMemories: shared,
      assets: assets,
      missingAssets: missingAssets,
    );
  }

  _StoryRestoreResult _importStory(Map<String, Object?> json, String imageDir) {
    final Map<String, Object?> storyJson = _obj(json['story']);
    final Map<String, Object?> worldJson = _obj(json['world']);
    final Map<String, Object?> branchJson = _obj(json['branch']);
    final Map<String, Object?> stateJson = _obj(json['state']);
    final DateTime now = runtime.clock.nowUtc();

    final String worldId = runtime.newId();
    final String storyId = runtime.newId();
    final String branchId = runtime.newId();
    final String personaId = runtime.newId();

    runtime.worlds.upsert(World(
      id: worldId,
      title: _str(worldJson['title'], 'Restored world'),
      premise: _str(worldJson['premise']),
      setting: _str(worldJson['setting']),
      rules: _str(worldJson['rules']),
      tone: _str(worldJson['tone']),
      extra: _obj(worldJson['extra']),
      createdAt: now,
      updatedAt: now,
    ));

    final Map<String, Object?> personaJson = _obj(worldJson['persona']);
    runtime.worlds.upsertPersona(Persona(
      id: personaId,
      worldId: worldId,
      name: _str(personaJson['name'], 'Me'),
      description: _str(personaJson['description']),
    ));

    final Map<String, String> castByName = <String, String>{};
    final Object? castRaw = worldJson['characters'];
    if (castRaw is List) {
      for (final Object? entry in castRaw) {
        final Map<String, Object?> c = _obj(entry);
        final String name = _str(c['name']);
        if (name.isEmpty) continue;
        final String id = runtime.newId();
        castByName[name] = id;
        runtime.worlds.upsertCharacter(Character(
          id: id,
          worldId: worldId,
          name: name,
          role: _str(c['role']),
          persona: _str(c['persona']),
          speechStyle: _str(c['speechStyle']),
          appearance: _str(c['appearance']),
          background: _str(c['background']),
          goals: _list(c['goals']),
          forbidden: _list(c['forbidden']),
          speechExamples: _list(c['speechExamples']),
          importance: _int(c['importance'], 3).clamp(1, 5),
          aliases: _list(c['aliases']),
          extra: _obj(c['extra']),
        ));
      }
    }

    final Object? loreRaw = worldJson['lore'];
    if (loreRaw is List) {
      for (final Object? entry in loreRaw) {
        final Map<String, Object?> l = _obj(entry);
        final String title = _str(l['title']);
        if (title.isEmpty) continue;
        runtime.worlds.upsertLore(LoreEntry(
          id: l['worldview'] == true ? WorldDao.worldviewId(worldId) : runtime.newId(),
          worldId: worldId,
          title: title,
          content: _str(l['content']),
          keys: _list(l['keys']),
          secondaryKeys: _list(l['secondaryKeys']),
          priority: _int(l['priority'], 3),
          enabled: l['enabled'] != false,
          constant: l['constant'] == true,
          caseSensitive: l['caseSensitive'] == true,
          probability: _int(l['probability'], 100).clamp(0, 100),
          position: _str(l['position'], kLorePosAfterChar),
          depth: _int(l['depth'], 4).clamp(0, 12),
          recursive: l['recursive'] == true,
          insertionOrder: _int(l['insertionOrder'], 100),
          selective: l['selective'] != false,
          selectiveLogic: _int(l['selectiveLogic'], 0).clamp(0, 3),
          matchWholeWords: l['matchWholeWords'] == true,
          characterId: castByName[_str(l['characterName'])],
          storyId: l['storyScoped'] == true ? storyId : null,
        ));
      }
    }

    // Assets before messages: image paths must be remapped in the transcript.
    final Map<String, String> pathMap = <String, String>{};
    int assetCount = 0;
    int missingCount = 0;
    final Object? assetsRaw = json['assets'];
    if (assetsRaw is List) {
      for (final Object? entry in assetsRaw) {
        final Map<String, Object?> a = _obj(entry);
        final String oldPath = _str(a['local_path']);
        final String id = runtime.newId();
        String newPath = oldPath;
        String mime = _str(a['mime']);
        int width = _int(a['width']);
        int height = _int(a['height']);
        int byteSize = _int(a['byte_size']);
        String hash = _str(a['content_hash']);
        bool missing = false;
        final String encoded = _str(a['bytes']);
        if (encoded.isNotEmpty) {
          try {
            final List<int> bytes = base64Decode(encoded);
            final ImageProbe probe = probeImage(bytes);
            if (!probe.ok) continue;
            final Directory dir = Directory(imageDir);
            if (!dir.existsSync()) dir.createSync(recursive: true);
            newPath = p.join(dir.path, '$id.${probe.extension}');
            File(newPath).writeAsBytesSync(bytes, flush: true);
            mime = probe.mime;
            width = probe.width;
            height = probe.height;
            byteSize = bytes.length;
            hash = sha256.convert(bytes).toString();
          } on Object {
            continue;
          }
        } else {
          missing = oldPath.isEmpty || !File(oldPath).existsSync();
          if (missing) missingCount += 1;
        }
        runtime.art.insert(ArtAsset(
          id: id,
          localPath: newPath,
          createdAt: now,
          storyId: storyId,
          worldId: worldId,
          contentHash: hash,
          mime: mime,
          width: width,
          height: height,
          byteSize: byteSize,
          source: ArtSource.values.firstWhere(
            (ArtSource e) => e.name == _str(a['source_type']),
            orElse: () => ArtSource.generated,
          ),
          prompt: _str(a['prompt']),
          negativePrompt: _str(a['negative_prompt']),
          model: _str(a['model']),
          mode: imageModeFrom(_str(a['mode'])),
          seed: _intOrNull(a['seed']),
          refAssetIds: _stringList(a['ref_asset_ids']),
          tags: _stringList(a['tags']),
          missing: missing,
          updatedAt: now,
        ));
        assetCount += 1;
        if (oldPath.isNotEmpty && newPath.isNotEmpty) pathMap[oldPath] = newPath;
      }
    }

    final Map<String, Object?> settingsJson = _obj(storyJson['settings']);
    final String coverPath = _str(storyJson['coverPath']);
    runtime.stories.create(
      Story(
        id: storyId,
        worldId: worldId,
        title: _str(storyJson['title'], 'Restored story'),
        personaId: personaId,
        synopsis: _str(storyJson['synopsis']),
        activeBranchId: branchId,
        coverPath: coverPath.isEmpty ? null : (pathMap[coverPath] ?? coverPath),
        createdAt: _dt(storyJson['createdAt'], now),
        updatedAt: _dt(storyJson['createdAt'], now),
        settings: settingsJson.isEmpty
            ? StorySettings.defaults
            : StorySettings.fromJson(settingsJson),
      ),
      Branch(
        id: branchId,
        storyId: storyId,
        name: _str(branchJson['name'], 'main'),
        isMain: true,
        headVersion: _int(branchJson['headVersion']),
        createdAt: now,
      ),
    );

    final StoryState state = StoryState.fromJson(stateJson);
    final Object? messagesRaw = json['messages'];
    int index = 0;
    if (messagesRaw is List) {
      for (final Object? entry in messagesRaw) {
        final Map<String, Object?> m = _obj(entry);
        final List<String> images = _stringList(m['images'])
            .map((String path) => pathMap[path] ?? path)
            .toList(growable: false);
        index++;
        runtime.messages.insert(Message(
          id: runtime.newId(),
          storyId: storyId,
          branchId: branchId,
          seq: _int(m['seq'], index),
          role: _enumByName(MessageRole.values, _str(m['role']), MessageRole.narrator),
          kind: _enumByName(MessageKind.values, _str(m['kind']), MessageKind.text),
          content: _str(m['content']),
          imagePaths: images,
          edited: m['edited'] == true,
          createdAt: _dt(m['createdAt'], now),
        ));
      }
    }

    runtime.states.insertSnapshot(
      id: runtime.newId(),
      storyId: storyId,
      branchId: branchId,
      version: _int(branchJson['headVersion']),
      seq: index,
      state: state,
      reason: 'import',
      createdAt: now,
    );

    final Object? memoriesRaw = json['memories'];
    if (memoriesRaw is List) {
      for (final Object? entry in memoriesRaw) {
        final Map<String, Object?> m = _obj(entry);
        final String content = _str(m['content']);
        if (content.isEmpty) continue;
        runtime.memory.insert(MemoryRecord(
          id: runtime.newId(),
          storyId: storyId,
          branchId: branchId,
          layer: _enumByName(MemoryLayer.values, _str(m['layer']), MemoryLayer.scene),
          cognition: _enumByName(
            CognitionLayer.values,
            _str(m['cognition'], 'objective'),
            CognitionLayer.objective,
          ),
          content: content,
          importance: _int(m['importance'], 3),
          pinned: m['pinned'] == true,
          fromSeq: _intOrNull(m['fromSeq']),
          toSeq: _intOrNull(m['toSeq']),
          conflictKey: _strOrNull(m['conflictKey']),
          status: MemoryStatus.values.firstWhere(
            (MemoryStatus e) => e.name == _str(m['status']),
            orElse: () => MemoryStatus.active,
          ),
          tags: _stringList(m['tags']),
          createdAt: now,
        ));
      }
    }

    // Shared facts are restored as copies owned by the re-keyed character, so
    // the restored story never points at an id that does not exist here.
    int sharedCount = 0;
    final Object? sharedRaw = json['sharedMemories'];
    if (sharedRaw is List) {
      for (final Object? entry in sharedRaw) {
        final Map<String, Object?> m = _obj(entry);
        final String content = _str(m['content']);
        final String ownerName = _str(m['ownerName']);
        final String? ownerId = castByName[ownerName];
        if (content.isEmpty || ownerId == null) continue;
        final bool inserted = runtime.memory.insertSharedIfAbsent(MemoryRecord(
          id: runtime.newId(),
          layer: _enumByName(MemoryLayer.values, _str(m['layer']), MemoryLayer.canon),
          cognition: CognitionLayer.objective,
          content: content,
          importance: _int(m['importance'], 4),
          pinned: m['pinned'] != false,
          tags: _stringList(m['tags']),
          createdAt: now,
          scope: MemoryScope.character,
          ownerCharacterId: ownerId,
          sourceStoryId: storyId,
          sourceBranchId: branchId,
          status: MemoryStatus.values.firstWhere(
            (MemoryStatus e) => e.name == _str(m['status']),
            orElse: () => MemoryStatus.active,
          ),
          conflictKey: _strOrNull(m['conflictKey']),
          updatedAt: now,
        ));
        if (inserted) sharedCount += 1;
      }
    }

    // Task history is restored without its old asset/message ids (those were
    // re-keyed), and anything non-terminal becomes "interrupted" so no restored
    // row can pretend a remote job is still running.
    final Object? tasksRaw = json['imageTasks'];
    if (tasksRaw is List) {
      for (final Object? entry in tasksRaw) {
        final Map<String, Object?> t = _obj(entry);
        final ImageTaskState state = imageTaskStateFrom(_str(t['state']));
        final bool terminal = state == ImageTaskState.success ||
            state == ImageTaskState.failed ||
            state == ImageTaskState.cancelled ||
            state == ImageTaskState.interrupted;
        runtime.imageTasks.insert(ImageTask(
          id: runtime.newId(),
          storyId: storyId,
          branchId: branchId,
          mode: imageModeFrom(_str(t['mode'])),
          state: terminal ? state : ImageTaskState.interrupted,
          prompt: _str(t['prompt']),
          negativePrompt: _str(t['negativePrompt']),
          requestJson: _str(t['request'], '{}'),
          errorKind: _strOrNull(t['errorKind']),
          errorMessage: _strOrNull(t['errorMessage']),
          attempts: _int(t['attempts']),
          createdAt: now,
          updatedAt: now,
        ));
      }
    }

    final Object? threadsRaw = json['threads'];    if (threadsRaw is List) {
      for (final Object? entry in threadsRaw) {
        final Map<String, Object?> t = _obj(entry);
        final String title = _str(t['title']);
        if (title.isEmpty) continue;
        runtime.narrative.upsertThread(NarrativeThread(
          id: runtime.newId(),
          storyId: storyId,
          branchId: branchId,
          title: title,
          summary: _str(t['summary']),
          status: _enumByName(
            ThreadStatus.values,
            _str(t['status'], 'active'),
            ThreadStatus.active,
          ),
          nextBeatHint: _str(t['nextBeatHint']),
          createdAt: now,
        ));
      }
    }

    // Outline: free text, on/off switch and per-node progress. Backups made
    // before the outline feature simply have no such key and restore as-is.
    final Map<String, Object?> outlineJson = _obj(json['outline']);
    if (outlineJson.isNotEmpty) {
      runtime.outlines.upsertOutline(StoryOutline(
        storyId: storyId,
        text: _str(outlineJson['text']),
        enabled: outlineJson['enabled'] != false,
        minTurns: _int(outlineJson['minTurns']).clamp(0, 20),
        maxTurns: _int(outlineJson['maxTurns']).clamp(0, 50),
        updatedAt: now,
      ));
      final Object? outlineNodesRaw = outlineJson['nodes'];
      if (outlineNodesRaw is List) {
        int pos = 0;
        for (final Object? entry in outlineNodesRaw) {
          final Map<String, Object?> n = _obj(entry);
          final String title = _str(n['title']);
          final String detail = _str(n['detail']);
          if (title.isEmpty && detail.isEmpty) continue;
          runtime.outlines.upsertNode(OutlineNode(
            id: runtime.newId(),
            storyId: storyId,
            position: _int(n['position'], pos),
            title: title,
            detail: detail,
            status: _enumByName(
              OutlineNodeStatus.values,
              _str(n['status'], 'pending'),
              OutlineNodeStatus.pending,
            ),
            completedSeq: _intOrNull(n['completedSeq']),
            createdAt: now,
          ));
          pos += 1;
        }
      }
    }

    return _StoryRestoreResult(shared: sharedCount, assets: assetCount, missing: missingCount);
  }
}

class RestoreSummary {
  const RestoreSummary({
    required this.stories,
    required this.sharedMemories,
    required this.assets,
    required this.missingAssets,
  });

  final int stories;
  final int sharedMemories;
  final int assets;
  final int missingAssets;
}

class _StoryRestoreResult {
  const _StoryRestoreResult({required this.shared, required this.assets, required this.missing});

  final int shared;
  final int assets;
  final int missing;
}

Map<String, Object?> _obj(Object? value) {
  if (value is Map) {
    return value.map<String, Object?>(
      (Object? k, Object? v) => MapEntry<String, Object?>('$k', v),
    );
  }
  return <String, Object?>{};
}

String _str(Object? value, [String fallback = '']) {
  if (value == null) return fallback;
  if (value is String) return value;
  return '$value';
}

int _int(Object? value, [int fallback = 0]) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value) ?? fallback;
  return fallback;
}

List<String> _list(Object? value) {
  if (value is List) {
    return value
        .where((Object? e) => e != null)
        .map((Object? e) => '$e')
        .where((String e) => e.isNotEmpty)
        .toList(growable: false);
  }
  if (value is String && value.isNotEmpty) return <String>[value];
  return const <String>[];
}

int? _intOrNull(Object? value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value);
  return null;
}

DateTime _dt(Object? value, DateTime fallback) {
  if (value is DateTime) return value.toUtc();
  if (value is int) return DateTime.fromMillisecondsSinceEpoch(value, isUtc: true);
  if (value is String) {
    final DateTime? parsed = DateTime.tryParse(value);
    if (parsed != null) return parsed.toUtc();
  }
  return fallback;
}

List<String> _stringList(Object? value) {
  if (value is List) {
    return value.map<String>((Object? e) => '$e').toList(growable: false);
  }
  return const <String>[];
}

T _enumByName<T extends Enum>(List<T> values, String name, T fallback) {
  for (final T value in values) {
    if (value.name == name) return value;
  }
  return fallback;
}

String? _strOrNull(Object? value) {
  final String text = _str(value);
  return text.isEmpty ? null : text;
}
