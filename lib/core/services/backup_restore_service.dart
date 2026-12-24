import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../domain/asset.dart';
import '../domain/cast_proposal.dart';
import '../domain/common.dart';
import '../domain/image_task.dart';
import '../domain/memory.dart';
import '../domain/message.dart';
import '../domain/message_swipe.dart';
import '../domain/narrative.dart';
import '../domain/narrative_segments.dart';
import '../domain/outline.dart';
import '../domain/preset.dart';
import '../domain/story.dart';
import '../domain/story_state.dart';
import '../domain/world.dart';
import '../persistence/worlds_dao.dart' show WorldDao;
import '../text/regex_pipeline.dart';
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
    final String personaId = runtime.newId();

    runtime.worlds.upsert(World(
      id: worldId,
      title: _str(worldJson['title'], 'Restored world'),
      premise: _str(worldJson['premise']),
      setting: _str(worldJson['setting']),
      rules: _str(worldJson['rules']),
      tone: _str(worldJson['tone']),
      status: _enumByName(
        EntityStatus.values,
        _str(worldJson['status'], 'active'),
        EntityStatus.active,
      ),
      coverPath: _strOrNull(worldJson['coverPath']),
      extra: _obj(worldJson['extra']),
      createdAt: now,
      updatedAt: now,
    ));
    final String? oldWorldCover = _strOrNull(worldJson['coverPath']);

    final Map<String, Object?> personaJson = _obj(worldJson['persona']);
    runtime.worlds.upsertPersona(Persona(
      id: personaId,
      worldId: worldId,
      name: _str(personaJson['name'], 'Me'),
      description: _str(personaJson['description']),
    ));

    final Map<String, String> castByName = <String, String>{};
    final List<({String id, String? avatarPath})> restoredAvatars =
        <({String id, String? avatarPath})>[];
    final Object? castRaw = worldJson['characters'];
    if (castRaw is List) {
      for (final Object? entry in castRaw) {
        final Map<String, Object?> c = _obj(entry);
        final String name = _str(c['name']);
        if (name.isEmpty) continue;
        final String id = runtime.newId();
        castByName[name] = id;
        final String? avatarPath = _strOrNull(c['avatarPath']);
        if (avatarPath != null) restoredAvatars.add((id: id, avatarPath: avatarPath));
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
          sortOrder: _int(c['sortOrder']),
          isNarrator: c['isNarrator'] == true,
          status: _enumByName(
            EntityStatus.values,
            _str(c['status'], 'active'),
            EntityStatus.active,
          ),
          avatarPath: avatarPath,
          themeColor: c['themeColor'] is num ? (c['themeColor']! as num).toInt() : null,
          identityId: _strOrNull(c['identityId']),
          extra: _obj(c['extra']),
          cardJson: _obj(c['cardJson']),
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
          sourceKind: _str(l['sourceKind'], kLoreSourceManual),
          sourceRef: _str(l['sourceRef']),
          useRegex: l['useRegex'] == true || l['useRegex'] == 1,
          injectionRole: _strOrNull(l['injectionRole']) ?? 'system',
          budgetProtected: l['budgetProtected'] == true || l['budgetProtected'] == 1,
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
    // Asset paths are remapped after the cast/world rows exist; update the
    // restored references now that the new paths are known.
    for (final ({String id, String? avatarPath}) entry in restoredAvatars) {
      final String mapped = pathMap[entry.avatarPath] ?? '';
      if (mapped.isEmpty || mapped == entry.avatarPath) continue;
      final Character? existing = runtime.worlds.characterById(entry.id);
      if (existing != null) {
        runtime.worlds.upsertCharacter(existing.copyWith(avatarPath: mapped));
      }
    }
    if (oldWorldCover != null && pathMap.containsKey(oldWorldCover)) {
      final World? existing = runtime.worlds.byId(worldId);
      if (existing != null) {
        runtime.worlds.upsert(existing.copyWith(coverPath: pathMap[oldWorldCover]));
      }
    }

    final Map<String, Object?> settingsJson = _obj(storyJson['settings']);
    StorySettings restoredSettings =
        settingsJson.isEmpty ? StorySettings.defaults : StorySettings.fromJson(settingsJson);
    final String? topActivePresetId = _strOrNull(json['activePresetId']);
    if (restoredSettings.activePresetId == null && topActivePresetId != null) {
      restoredSettings = restoredSettings.copyWith(activePresetId: topActivePresetId);
    }
    final String coverPath = _str(storyJson['coverPath']);

    // Branch set: v3 exports carry every branch; v1/v2 have one legacy branch.
    final List<Map<String, Object?>> branchJsons = <Map<String, Object?>>[];
    final Object? branchesRaw = json['branches'];
    if (branchesRaw is List && branchesRaw.isNotEmpty) {
      for (final Object? entry in branchesRaw) {
        final Map<String, Object?> b = _obj(entry);
        if (b.isEmpty) continue;
        branchJsons.add(b);
      }
    }
    if (branchJsons.isEmpty) {
      branchJsons.add(<String, Object?>{
        ...branchJson,
        'isMain': true,
        'isActive': true,
        'state': stateJson,
        'messages': json['messages'],
      });
    }
    final List<String> branchNewIds = <String>[];
    final Map<String, String> branchIdMap = <String, String>{};
    for (final Map<String, Object?> b in branchJsons) {
      final String newId = runtime.newId();
      branchNewIds.add(newId);
      final String oldId = _str(b['id']);
      if (oldId.isNotEmpty) branchIdMap[oldId] = newId;
    }
    int mainIndex = branchJsons.indexWhere((Map<String, Object?> b) => b['isMain'] == true);
    if (mainIndex < 0) mainIndex = 0;
    int activeIndex = branchJsons.indexWhere((Map<String, Object?> b) => b['isActive'] == true);
    if (activeIndex < 0) activeIndex = mainIndex;
    final String mainBranchId = branchNewIds[mainIndex];
    final String activeBranchId = branchNewIds[activeIndex];
    final String oldStoryId = _str(storyJson['id']);

    runtime.stories.create(
      Story(
        id: storyId,
        worldId: worldId,
        title: _str(storyJson['title'], 'Restored story'),
        personaId: personaId,
        synopsis: _str(storyJson['synopsis']),
        activeBranchId: activeBranchId,
        coverPath: coverPath.isEmpty ? null : (pathMap[coverPath] ?? coverPath),
        createdAt: _dt(storyJson['createdAt'], now),
        updatedAt: _dt(storyJson['createdAt'], now),
        settings: restoredSettings,
      ),
      Branch(
        id: mainBranchId,
        storyId: storyId,
        name: _str(branchJsons[mainIndex]['name'], 'main'),
        isMain: true,
        headVersion: _int(branchJsons[mainIndex]['headVersion']),
        archived: branchJsons[mainIndex]['archived'] == true,
        createdAt: _dt(branchJsons[mainIndex]['createdAt'], now),
      ),
    );
    for (int i = 0; i < branchJsons.length; i += 1) {
      if (i == mainIndex) continue;
      final Map<String, Object?> b = branchJsons[i];
      runtime.stories.insertBranch(Branch(
        id: branchNewIds[i],
        storyId: storyId,
        name: _str(b['name'], 'branch ${i + 1}'),
        isMain: false,
        archived: b['archived'] == true,
        headVersion: _int(b['headVersion']),
        createdAt: _dt(b['createdAt'], now),
      ));
    }
    if (activeIndex != mainIndex) {
      runtime.stories.setActiveBranch(storyId, activeBranchId);
    }

    final String branchId = activeBranchId;

    // Presets keep their original ids (upsert is idempotent) so both global and
    // story activePresetId references stay valid without remapping.
    final Object? presetsRaw = json['presets'];
    if (presetsRaw is List) {
      for (final Object? entry in presetsRaw) {
        final Map<String, Object?> p = _obj(entry);
        final String presetId = _str(p['id']);
        if (presetId.isEmpty) continue;
        final Map<String, Object?> row = <String, Object?>{
          'id': presetId,
          'story_id': p['story_id'] == null ? null : storyId,
          'name': _str(p['name'], 'Preset'),
          'description': _str(p['description']),
          'blocks': _jsonText(p['blocks'], '[]'),
          'prefill': _str(p['prefill']),
          'authors_note': _str(p['authors_note']),
          'authors_note_depth': _int(p['authors_note_depth'], 4),
          'enabled': p['enabled'] == false || p['enabled'] == 0 ? 0 : 1,
          'is_default': p['is_default'] == true || p['is_default'] == 1 ? 1 : 0,
          'prompt_order': _jsonText(p['prompt_order'] ?? p['promptOrder'], '[]'),
          'prompt_order_groups':
              _jsonText(p['prompt_order_groups'] ?? p['promptOrderGroups'], '{}'),
          'sampling_json': _jsonText(p['sampling_json'] ?? p['samplingJson'], '{}'),
          'raw_extensions': _jsonText(p['raw_extensions'] ?? p['rawExtensions'], '{}'),
          'source': _strOrNull(p['source']) ?? 'manual',
          'revision': _int(p['revision'], 1),
          'created_at': _int(p['created_at'], now.millisecondsSinceEpoch),
          'updated_at': _int(p['updated_at'], now.millisecondsSinceEpoch),
        };
        runtime.presets.upsert(Preset.fromRow(row));
      }
    }

    // Regex rules keep their ids; story-bound rules point at the new story.
    final Object? regexRaw = json['regexRules'];
    if (regexRaw is List) {
      for (final Object? entry in regexRaw) {
        final Map<String, Object?> r = _obj(entry);
        if (_str(r['id']).isEmpty) continue;
        final Map<String, Object?> row = <String, Object?>{
          ...r,
          'story_id': r['story_id'] == null ? null : storyId,
          'source_json': _jsonText(r['source_json'], '{}'),
        };
        final DateTime? at = r['created_at'] is int
            ? DateTime.fromMillisecondsSinceEpoch(r['created_at']! as int, isUtc: true)
            : null;
        runtime.regexes.upsert(RegexRule.fromRow(row), at: at);
      }
    }

    final Object? branchVarsRaw = json['branchVariables'];
    if (branchVarsRaw is Map) {
      branchVarsRaw.forEach((Object? k, Object? v) {
        final String oldBranchId = '$k';
        final String? mapped =
            branchIdMap[oldBranchId] ?? (branchIdMap.isEmpty ? activeBranchId : null);
        if (mapped == null) return;
        runtime.progress.writeVariables(mapped, _obj(v), now);
      });
    }

    final Map<String, String> messageIdMap = <String, String>{};
    for (int i = 0; i < branchJsons.length; i += 1) {
      final Map<String, Object?> b = branchJsons[i];
      final String targetBranchId = branchNewIds[i];
      final Object? messagesRaw = i == activeIndex
          ? (json['branches'] is List ? b['messages'] : json['messages'])
          : b['messages'];
      int index = 0;
      if (messagesRaw is List) {
        for (final Object? entry in messagesRaw) {
          final Map<String, Object?> m = _obj(entry);
          final List<String> images = _stringList(m['images'])
              .map((String path) => pathMap[path] ?? path)
              .toList(growable: false);
          final String? characterName = _strOrNull(m['characterName']);
          final String? speakerName = _strOrNull(m['speaker']);
          final String? characterId = characterName != null
              ? castByName[characterName]
              : (m['role'] == MessageRole.character.name ? castByName[speakerName] : null);
          index++;
          final String newMessageId = runtime.newId();
          final String? oldId = _strOrNull(m['id']);
          if (oldId != null) messageIdMap[oldId] = newMessageId;
          runtime.messages.insert(Message(
            id: newMessageId,
            storyId: storyId,
            branchId: targetBranchId,
            seq: _int(m['seq'], index),
            role: _enumByName(MessageRole.values, _str(m['role']), MessageRole.narrator),
            kind: _enumByName(MessageKind.values, _str(m['kind']), MessageKind.text),
            characterId: characterId,
            content: _str(m['content']),
            reasoning: _str(m['reasoning']),
            segments: _segmentsOf(m['segments']),
            meta: _obj(m['meta']),
            imagePaths: images,
            edited: m['edited'] == true,
            deleted: m['deleted'] == true,
            version: _int(m['version']),
            includeInPrompt: m['includeInPrompt'] != false,
            activeSwipeIndex: _int(m['activeSwipeIndex']),
            createdAt: _dt(m['createdAt'], now),
          ));
          // Candidate versions + edit history travel with the message. Each
          // swipe carrying an exported snapshot gets its own fresh version-0
          // snapshot so candidates never share or cross-bind snapshots.
          final Object? swipesRaw = m['swipes'];
          if (swipesRaw is List) {
            for (final Object? swipeEntry in swipesRaw) {
              final Map<String, Object?> sw = _obj(swipeEntry);
              String? swipeSnapshotId;
              final Object? snapRaw = sw['stateSnapshot'];
              if (snapRaw is Map) {
                swipeSnapshotId = runtime.newId();
                runtime.states.insertSnapshot(
                  id: swipeSnapshotId,
                  storyId: storyId,
                  branchId: targetBranchId,
                  version: 0,
                  seq: _int(m['seq'], index),
                  state: StoryState.fromJson(_obj(snapRaw)),
                  reason: 'swipe-candidate',
                  createdAt: _dt(sw['createdAt'], now),
                );
              }
              runtime.swipes.insert(MessageSwipe(
                id: runtime.newId(),
                messageId: newMessageId,
                branchId: targetBranchId,
                swipeIndex: _int(sw['swipeIndex']),
                content: _str(sw['content']),
                segments: _segmentsOf(sw['segments']),
                reasoning: _str(sw['reasoning']),
                statePatchId: _strOrNull(sw['statePatchId']),
                stateSnapshotId: swipeSnapshotId,
                patchId: _strOrNull(sw['patchId']),
                stateSnapshotSeq: _intOrNull(sw['stateSnapshotSeq']),
                meta: _obj(sw['meta']),
                // Turns are not restored; never leave a dangling turn id.
                turnId: null,
                createdAt: _dt(sw['createdAt'], now),
              ));
            }
          }
          final Object? revisionsRaw = m['revisions'];
          if (revisionsRaw is List) {
            for (final Object? revEntry in revisionsRaw) {
              final Map<String, Object?> rev = _obj(revEntry);
              runtime.messages.insertRevision(MessageRevision(
                id: runtime.newId(),
                messageId: newMessageId,
                content: _str(rev['content']),
                reason: _str(rev['reason']),
                editedBy: _enumByName(
                  RevisionAuthor.values,
                  _str(rev['editedBy']),
                  RevisionAuthor.user,
                ),
                createdAt: _dt(rev['createdAt'], now),
              ));
            }
          }
        }
      }
      final Object? branchStateRaw = b['state'];
      final Map<String, Object?> branchStateJson = branchStateRaw is Map
          ? _obj(branchStateRaw)
          : (i == activeIndex ? stateJson : <String, Object?>{});
      if (branchStateJson.isNotEmpty) {
        runtime.states.insertSnapshot(
          id: runtime.newId(),
          storyId: storyId,
          branchId: targetBranchId,
          version: _int(b['headVersion']),
          seq: index,
          state: StoryState.fromJson(branchStateJson),
          reason: 'import',
          createdAt: now,
        );
      }
    }

    final Map<String, String> memoryIdMap = <String, String>{};
    final List<MemoryRecord> restoredMemories = <MemoryRecord>[];
    final List<String?> restoredSupersedes = <String?>[];
    final Object? memoriesRaw = json['memories'];
    if (memoriesRaw is List) {
      for (final Object? entry in memoriesRaw) {
        final Map<String, Object?> m = _obj(entry);
        final String content = _str(m['content']);
        if (content.isEmpty) continue;
        final String newId = runtime.newId();
        final String? oldId = _strOrNull(m['id']);
        if (oldId != null) memoryIdMap[oldId] = newId;
        final String? oldBranch = _strOrNull(m['branchId']);
        final String targetBranchId =
            (oldBranch != null ? branchIdMap[oldBranch] : null) ?? branchId;
        final String? oldSourceBranch = _strOrNull(m['sourceBranchId']);
        final String? characterId =
            castByName[_str(m['characterName'])] ?? castByName[_str(m['character'])];
        final MemoryRecord record = MemoryRecord(
          id: newId,
          storyId: storyId,
          branchId: targetBranchId,
          layer: _enumByName(MemoryLayer.values, _str(m['layer']), MemoryLayer.scene),
          cognition: _enumByName(
            CognitionLayer.values,
            _str(m['cognition'], 'objective'),
            CognitionLayer.objective,
          ),
          characterId: characterId,
          content: content,
          importance: _int(m['importance'], 3),
          pinned: m['pinned'] == true,
          stale: m['stale'] == true,
          fromSeq: _intOrNull(m['fromSeq']),
          toSeq: _intOrNull(m['toSeq']),
          sourceTurnId: _strOrNull(m['sourceTurnId']),
          conflictKey: _strOrNull(m['conflictKey']),
          status: MemoryStatus.values.firstWhere(
            (MemoryStatus e) => e.name == _str(m['status']),
            orElse: () => MemoryStatus.active,
          ),
          tags: _stringList(m['tags']),
          createdAt: _dt(m['createdAt'], now),
          scope: MemoryScope.values.firstWhere(
            (MemoryScope e) => e.name == _str(m['scope'], 'story'),
            orElse: () => MemoryScope.story,
          ),
          ownerCharacterId: castByName[_str(m['ownerName'])],
          sourceStoryId: oldStoryId.isNotEmpty && _str(m['sourceStoryId']) == oldStoryId
              ? storyId
              : _strOrNull(m['sourceStoryId']),
          sourceBranchId:
              oldSourceBranch == null ? null : (branchIdMap[oldSourceBranch] ?? branchId),
          sourceMessageId: messageIdMap[_str(m['sourceMessageId'])],
          updatedAt: _dt(m['updatedAt'], now),
          meta: _obj(m['meta']),
        );
        runtime.memory.insert(record);
        restoredMemories.add(record);
        restoredSupersedes.add(_strOrNull(m['supersedesId']));
      }
    }
    // Link supersedes only after every id exists in the new story.
    for (int i = 0; i < restoredMemories.length; i += 1) {
      final String? oldSupersedes = restoredSupersedes[i];
      if (oldSupersedes == null) continue;
      final String? mapped = memoryIdMap[oldSupersedes];
      if (mapped == null) continue;
      runtime.memory.update(restoredMemories[i].copyWith(supersedesId: mapped));
    }

    // Shared facts are restored as copies owned by the re-keyed character, so
    // the restored story never points at an id that does not exist here.
    int sharedCount = 0;
    final Map<String, String> sharedIdMap = <String, String>{};
    final Object? sharedRaw = json['sharedMemories'];
    if (sharedRaw is List) {
      for (final Object? entry in sharedRaw) {
        final Map<String, Object?> m = _obj(entry);
        final String content = _str(m['content']);
        final String ownerName = _str(m['ownerName']);
        final String? ownerId = castByName[ownerName];
        if (content.isEmpty || ownerId == null) continue;
        final String newId = runtime.newId();
        final String? oldId = _strOrNull(m['id']);
        if (oldId != null) sharedIdMap[oldId] = newId;
        final String? oldSourceBranch = _strOrNull(m['sourceBranchId']);
        final String? characterId = castByName[_str(m['characterName'])];
        final bool inserted = runtime.memory.insertSharedIfAbsent(MemoryRecord(
          id: newId,
          layer: _enumByName(MemoryLayer.values, _str(m['layer']), MemoryLayer.canon),
          cognition: _enumByName(
            CognitionLayer.values,
            _str(m['cognition'], 'objective'),
            CognitionLayer.objective,
          ),
          characterId: characterId,
          content: content,
          importance: _int(m['importance'], 4),
          pinned: m['pinned'] != false,
          stale: m['stale'] == true,
          tags: _stringList(m['tags']),
          createdAt: _dt(m['createdAt'], now),
          scope: MemoryScope.character,
          ownerCharacterId: ownerId,
          sourceStoryId: oldStoryId.isNotEmpty && _str(m['sourceStoryId']) == oldStoryId
              ? storyId
              : (oldStoryId.isNotEmpty ? null : storyId),
          sourceBranchId:
              oldSourceBranch == null ? branchId : (branchIdMap[oldSourceBranch] ?? branchId),
          sourceMessageId: messageIdMap[_str(m['sourceMessageId'])],
          sourceTurnId: _strOrNull(m['sourceTurnId']),
          status: MemoryStatus.values.firstWhere(
            (MemoryStatus e) => e.name == _str(m['status']),
            orElse: () => MemoryStatus.active,
          ),
          conflictKey: _strOrNull(m['conflictKey']),
          updatedAt: _dt(m['updatedAt'], now),
          meta: _obj(m['meta']),
        ));
        if (inserted) sharedCount += 1;
      }
    }

    // Per-character knowledge and secrets.
    final Object? knowledgeRaw = json['knowledge'];
    if (knowledgeRaw is List) {
      for (final Object? entry in knowledgeRaw) {
        final Map<String, Object?> k = _obj(entry);
        final String? characterId = castByName[_str(k['characterName'])];
        final String statement = _str(k['statement']);
        if (characterId == null || statement.isEmpty) continue;
        runtime.knowledge.upsert(KnowledgeEntry(
          id: runtime.newId(),
          storyId: storyId,
          characterId: characterId,
          subject: _str(k['subject']),
          statement: statement,
          certainty: (_num(k['certainty'], 0.8)).clamp(0.0, 1.0).toDouble(),
          knownSinceSeq: _intOrNull(k['knownSinceSeq']),
          secret: k['secret'] == true,
          createdAt: _dt(k['createdAt'], now),
        ));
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

    final Map<String, String> threadIdMap = <String, String>{};
    final Object? threadsRaw =
        json['narrativeThreads'] is List ? json['narrativeThreads'] : json['threads'];
    if (threadsRaw is List) {
      for (final Object? entry in threadsRaw) {
        final Map<String, Object?> t = _obj(entry);
        final String title = _str(t['title']);
        if (title.isEmpty) continue;
        final String newThreadId = runtime.newId();
        final String? oldId = _strOrNull(t['id']);
        if (oldId != null) threadIdMap[oldId] = newThreadId;
        runtime.narrative.upsertThread(NarrativeThread(
          id: newThreadId,
          storyId: storyId,
          branchId: branchId,
          title: title,
          summary: _str(t['summary']),
          status: _enumByName(
            ThreadStatus.values,
            _str(t['status'], 'active'),
            ThreadStatus.active,
          ),
          priority: _int(t['priority'], 3).clamp(1, 5),
          openedSeq: _intOrNull(t['openedSeq']),
          closedSeq: _intOrNull(t['closedSeq']),
          stakes: _str(t['stakes']),
          nextBeatHint: _str(t['nextBeatHint']),
          tags: _stringList(t['tags']),
          createdAt: _dt(t['createdAt'], now),
        ));
      }
    }

    // Narrative beats + offscreen events keep thread progress intact.
    final Object? beatsRaw = json['narrativeBeats'];
    if (beatsRaw is List) {
      for (final Object? entry in beatsRaw) {
        final Map<String, Object?> b = _obj(entry);
        final String? threadId = threadIdMap[_str(b['threadId'])];
        if (threadId == null) continue;
        runtime.narrative.insertBeat(NarrativeBeat(
          id: runtime.newId(),
          storyId: storyId,
          threadId: threadId,
          kind: _enumByName(BeatKind.values, _str(b['kind']), BeatKind.setup),
          note: _str(b['note']),
          seq: _intOrNull(b['seq']) ?? 0,
          // Turns are not restored; keep the label but drop the dangling id.
          turnId: null,
          createdAt: _dt(b['createdAt'], now),
        ));
      }
    }
    final Object? offscreenRaw = json['offscreen'];
    if (offscreenRaw is List) {
      for (final Object? entry in offscreenRaw) {
        final Map<String, Object?> e = _obj(entry);
        final String description = _str(e['description']);
        if (description.isEmpty) continue;
        final String? actorName = _strOrNull(e['actorName']);
        runtime.narrative.upsertOffscreen(OffscreenEvent(
          id: runtime.newId(),
          storyId: storyId,
          threadId: threadIdMap[_str(e['threadId'])],
          actorId: actorName == null ? null : castByName[actorName],
          description: description,
          dueSeq: _intOrNull(e['dueSeq']) ?? 0,
          resolved: e['resolved'] == true,
          createdAt: _dt(e['createdAt'], now),
        ));
      }
    }

    // Shared-memory preferences for this story.
    final Map<String, Object?> prefs = _obj(json['memoryPrefs']);
    if (prefs.isNotEmpty) {
      if (prefs['inheritsShared'] is bool) {
        runtime.memory.setStoryInherits(storyId, prefs['inheritsShared']! as bool, now);
      }
      for (final String oldId in _stringList(prefs['excludedSharedIds'])) {
        final String? mapped = sharedIdMap[oldId];
        if (mapped != null) runtime.memory.excludeFromStory(storyId, mapped, now);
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
            worldRef: _str(n['worldRef']),
            source: _str(n['source'], kOutlineSourceManual),
            createdAt: now,
          ));
          pos += 1;
        }
      }
    }

    // AI cast proposals: remap branch/message/character references; old
    // backups without this key restore unchanged.
    final Object? proposalsRaw = json['castProposals'];
    if (proposalsRaw is List) {
      for (final Object? entry in proposalsRaw) {
        final Map<String, Object?> p = _obj(entry);
        final CastProposalDraft? draft = CastProposalDraft.fromJson(p['payload']);
        if (draft == null) continue;
        final String? oldBranch = _strOrNull(p['branchId']);
        final String? characterName = _strOrNull(p['characterName']);
        runtime.castProposals.insert(CastProposal(
          id: runtime.newId(),
          storyId: storyId,
          branchId: oldBranch == null ? branchId : (branchIdMap[oldBranch] ?? branchId),
          turnId: _strOrNull(p['turnId']),
          messageId: messageIdMap[_str(p['messageId'])],
          draft: draft,
          status: castProposalStatusFrom(_str(p['status'], 'pending')),
          characterId: characterName == null ? null : castByName[characterName],
          createdAt: _dt(p['createdAt'], now),
          resolvedAt: p['resolvedAt'] == null ? null : _dt(p['resolvedAt'], now),
        ));
      }
    }

    // Progress events: remap branchId, mint fresh ids, decode JSON payloads.
    final Object? eventsRaw = json['progressEvents'];
    if (eventsRaw is List) {
      for (final Object? entry in eventsRaw) {
        final Map<String, Object?> e = _obj(entry);
        if (_str(e['kind']).isEmpty) continue;
        final String? oldBranch = _strOrNull(e['branchId']) ?? _strOrNull(e['branch_id']);
        final String targetBranch = (oldBranch != null ? branchIdMap[oldBranch] : null) ?? branchId;
        runtime.progress.recordEvent(
          id: runtime.newId(),
          storyId: storyId,
          branchId: targetBranch,
          seqAnchor: _int(e['seqAnchor'] ?? e['seq_anchor']),
          versionAnchor: _int(e['versionAnchor'] ?? e['version_anchor']),
          turnId: _strOrNull(e['turnId']) ?? _strOrNull(e['turn_id']),
          kind: _str(e['kind']),
          payload: e['payload'] is Map ? _obj(e['payload']) : _objFromJson(e['payload_json']),
          inverse: e['inverse'] is Map ? _obj(e['inverse']) : _objFromJson(e['inverse_json']),
          createdAt: _dt(e['createdAt'] ?? e['created_at'], now),
        );
      }
    }

    final Object? bannedRaw = json['bannedPhrases'];
    if (bannedRaw is List) {
      for (final Object? entry in bannedRaw) {
        final Map<String, Object?> b = _obj(entry);
        final String phrase = _str(b['phrase']);
        if (phrase.isEmpty) continue;
        final String scope = _strOrNull(b['scope']) ?? 'story';
        final String oldScopeId = _str(b['scope_id'] ?? b['scopeId']);
        final String targetScopeId;
        final String? targetStoryId;
        if (scope == 'global') {
          targetScopeId = oldScopeId;
          targetStoryId = null;
        } else if (scope == 'branch') {
          targetScopeId = branchIdMap[oldScopeId] ?? oldScopeId;
          targetStoryId = storyId;
        } else {
          targetScopeId = storyId;
          targetStoryId = storyId;
        }
        final String phraseId = _strOrNull(b['id']) ?? runtime.newId();
        runtime.auxiliary.insertBannedPhrase(
          id: phraseId,
          scope: scope,
          scopeId: targetScopeId,
          storyId: targetStoryId,
          phrase: phrase,
          note: _str(b['note']),
          createdAt: _dt(b['createdAt'] ?? b['created_at'], now),
        );
        if (b['enabled'] == false || b['enabled'] == 0) {
          runtime.auxiliary.setBannedPhraseEnabled(phraseId, false);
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

double _num(Object? value, [double fallback = 0]) {
  if (value is num) return value.toDouble();
  if (value is String) return double.tryParse(value) ?? fallback;
  return fallback;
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

String _jsonText(Object? value, String fallback) {
  if (value is String) return value.isEmpty ? fallback : value;
  if (value is Map || value is List) return jsonEncode(value);
  return fallback;
}

Map<String, Object?> _objFromJson(Object? value) {
  if (value is! String || value.trim().isEmpty) return <String, Object?>{};
  try {
    return _obj(jsonDecode(value));
  } on FormatException {
    return <String, Object?>{};
  }
}

List<NarrativeSegment> _segmentsOf(Object? raw) {
  if (raw is String) return segmentsFromJson(raw);
  if (raw is List) return segmentsFromJson(jsonEncode(raw));
  return const <NarrativeSegment>[];
}
