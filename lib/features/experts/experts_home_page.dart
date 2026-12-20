// Expert home: one story's four authoring surfaces, in the order they matter.
//
// These pages are the ones a writer reaches for when the prose is *almost*
// right - the model remembers the wrong thing, a thread never pays off, the
// voice drifts, a stray phrase keeps leaking through. Each tile says what the
// page actually changes, because "expert mode" without that sentence is just a
// list of nouns.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/story.dart';
import '../../l10n/strings.dart';
import 'memory_editor_page.dart';
import 'persona_manager_page.dart';
import 'regex_editor_page.dart';
import 'threads_editor_page.dart';

/// Opens the expert panel entry page for [storyId].
Future<void> openExpertsHome(BuildContext context, {required String storyId}) async {
  await Navigator.of(context).push<void>(MaterialPageRoute<void>(
    builder: (BuildContext context) => ExpertsHomePage(storyId: storyId),
  ));
}

class ExpertsHomePage extends ConsumerWidget {
  const ExpertsHomePage({super.key, required this.storyId});

  final String storyId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final Story? story = ref.watch(runtimeProvider).stories.byId(storyId);

    return Scaffold(
      appBar: AppBar(title: Text(s['experts.home.title'])),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(0, 8, 0, 24),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Text(
              story == null
                  ? s['experts.home.noStory']
                  : s.t('experts.home.storyLine', <String, Object?>{'title': story.title}),
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Text(
              s['experts.home.intro'],
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          _ExpertTile(
            icon: Icons.psychology_outlined,
            title: s['experts.memory.title'],
            detail: s['experts.home.memoryDetail'],
            onTap: story == null
                ? null
                : () => openMemoryEditor(context, storyId: storyId),
          ),
          _ExpertTile(
            icon: Icons.account_tree_outlined,
            title: s['experts.thread.title'],
            detail: s['experts.home.threadsDetail'],
            onTap: story == null
                ? null
                : () => openThreadsEditor(context, storyId: storyId),
          ),
          _ExpertTile(
            icon: Icons.badge_outlined,
            title: s['experts.persona.title'],
            detail: s['experts.home.personaDetail'],
            onTap: story == null
                ? null
                : () => openPersonaManager(context, storyId: storyId),
          ),
          _ExpertTile(
            icon: Icons.rule_outlined,
            title: s['experts.regex.title'],
            detail: s['experts.home.regexDetail'],
            onTap: story == null
                ? null
                : () => openRegexEditor(context, storyId: storyId),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 18, 16, 0),
            child: Text(
              s['experts.home.footnote'],
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.outline),
            ),
          ),
        ],
      ),
    );
  }
}

class _ExpertTile extends StatelessWidget {
  const _ExpertTile({
    required this.icon,
    required this.title,
    required this.detail,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String detail;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(icon, size: 22, color: scheme.primary),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      detail,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right, color: scheme.outline),
            ],
          ),
        ),
      ),
    );
  }
}
