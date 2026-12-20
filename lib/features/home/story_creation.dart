import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/story.dart';
import '../../core/domain/world.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/outline_service.dart';

/// Id of the story created most recently, so the shelf can jump straight in.
final StateProvider<String?> lastCreatedStoryProvider = StateProvider<String?>((Ref ref) => null);

/// Creates a story and its main branch.
///
/// A world without a player persona used to make this return null, which the
/// caller still navigated to as `/story/null`. Instead the missing persona is
/// created here as the default "我" — a story cannot exist without one, and the
/// alternative (blocking the user with a separate setup screen) is worse for a
/// first-run flow. Callers must still check the result before navigating.
Future<String?> createStory(
  WidgetRef ref, {
  required String worldId,
  required String title,
  String synopsis = '',
}) async {
  final String? storyId = createStoryWithRuntime(
    ref.read(runtimeProvider),
    worldId: worldId,
    title: title,
    synopsis: synopsis,
  );
  if (storyId == null) return null;
  ref.read(lastCreatedStoryProvider.notifier).state = storyId;
  ref.invalidate(storiesProvider);
  ref.invalidate(worldsProvider);
  return storyId;
}

/// UI-free core of [createStory], so the "no persona" repair is unit-testable.
///
/// Returns null only when the world itself does not exist; a missing persona is
/// created as the default "我" rather than producing an unusable story.
String? createStoryWithRuntime(
  AppRuntime runtime, {
  required String worldId,
  required String title,
  String synopsis = '',
}) {
  final World? world = runtime.worlds.byId(worldId);
  if (world == null) return null;
  final DateTime now = runtime.clock.nowUtc();
  Persona? persona = runtime.worlds.personas(worldId).firstOrNull;
  if (persona == null) {
    persona = Persona(
      id: runtime.newId(),
      worldId: worldId,
      name: '我',
      description: '玩家本人',
    );
    runtime.worlds.upsertPersona(persona);
  }
  final String storyId = runtime.newId();
  final String branchId = runtime.newId();
  runtime.stories.create(
    Story(
      id: storyId,
      worldId: worldId,
      title: title,
      personaId: persona.id,
      synopsis: synopsis,
      activeBranchId: branchId,
      createdAt: now,
      updatedAt: now,
    ),
    Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: now),
  );
  // A world may carry an outline template (e.g. from the creation workshop);
  // a new story starts with it already split into steerable nodes.
  final Object? template = world.extra['outlineTemplate'];
  if (template is String && template.trim().isNotEmpty) {
    runtime.outlineService.setText(storyId, template);
    runtime.outlineService.replaceNodes(storyId, OutlineService.splitText(template));
  }
  return storyId;
}
