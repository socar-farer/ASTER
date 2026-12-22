// Persona manager: the few sentences the player "is" for this story.
//
// A persona is injected ahead of the character sheet, so editing it silently
// changes every future turn's voice. The page keeps the list next to the
// current-story marker for that reason: switching is one tap, but it must be a
// deliberate, visible action rather than a side effect of editing.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/story.dart';
import '../../core/domain/world.dart';
import '../../core/failures.dart';
import '../../core/logger.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';

/// Opens the persona manager for the world of [storyId].
Future<void> openPersonaManager(BuildContext context, {required String storyId}) async {
  await Navigator.of(context).push<void>(MaterialPageRoute<void>(
    builder: (BuildContext context) => PersonaManagerPage(storyId: storyId),
  ));
}

class PersonaManagerPage extends ConsumerStatefulWidget {
  const PersonaManagerPage({super.key, required this.storyId});

  final String storyId;

  @override
  ConsumerState<PersonaManagerPage> createState() => _PersonaManagerPageState();
}

class _PersonaManagerPageState extends ConsumerState<PersonaManagerPage> {
  Story? _story;
  World? _world;
  List<Persona> _personas = const <Persona>[];

  @override
  void initState() {
    super.initState();
    _load(notify: false);
  }

  void _load({bool notify = true}) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    final World? world =
        story == null ? null : runtime.worlds.byId(story.worldId);
    final List<Persona> personas =
        world == null ? const <Persona>[] : runtime.worlds.personas(world.id);
    if (!mounted) return;
    if (notify) {
      setState(() {
        _story = story;
        _world = world;
        _personas = personas;
      });
    } else {
      _story = story;
      _world = world;
      _personas = personas;
    }
  }

  void _snack(String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message),
      duration: const Duration(milliseconds: 1800),
    ));
  }

  String _errorText(Object error) =>
      error is AppException ? redact(error.message) : redact('$error');

  // ------------------------------------------------------------------ actions

  Future<void> _edit({Persona? existing}) async {
    final World? world = _world;
    final Story? story = _story;
    if (world == null || story == null) return;
    final AppStrings s = ref.read(stringsProvider);
    final TextEditingController name = TextEditingController(text: existing?.name ?? '');
    final TextEditingController description =
        TextEditingController(text: existing?.description ?? '');
    final TextEditingController appearance =
        TextEditingController(text: existing?.appearance ?? '');
    final TextEditingController speech =
        TextEditingController(text: existing?.speechStyle ?? '');
    final TextEditingController pronouns =
        TextEditingController(text: existing?.pronouns ?? '');

    final bool? saved = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(existing == null
            ? s['experts.persona.add']
            : s['experts.persona.edit']),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              TextField(
                controller: name,
                decoration: InputDecoration(labelText: s['experts.persona.name']),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: description,
                minLines: 3,
                maxLines: 6,
                decoration: InputDecoration(labelText: s['experts.persona.description']),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: appearance,
                minLines: 2,
                maxLines: 4,
                decoration: InputDecoration(labelText: s['experts.persona.appearance']),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: speech,
                minLines: 2,
                maxLines: 4,
                decoration: InputDecoration(labelText: s['experts.persona.speechStyle']),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: pronouns,
                decoration: InputDecoration(labelText: s['experts.persona.pronouns']),
              ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['common.save']),
          ),
        ],
      ),
    );
    if (saved != true || !mounted) return;
    if (name.text.trim().isEmpty) {
      _snack(s['experts.persona.nameEmpty']);
      return;
    }
    final AppRuntime runtime = ref.read(runtimeProvider);
    try {
      runtime.worlds.upsertPersona(Persona(
        id: existing?.id ?? runtime.newId(),
        worldId: world.id,
        name: name.text.trim(),
        description: description.text.trim(),
        appearance: appearance.text.trim(),
        speechStyle: speech.text.trim(),
        pronouns: pronouns.text.trim(),
        extra: existing?.extra ?? const <String, Object?>{},
      ));
      _load();
      _snack(existing == null ? s['experts.added'] : s['experts.saved']);
    } on Object catch (error) {
      if (!mounted) return;
      _snack(s.t('experts.error', <String, Object?>{'error': _errorText(error)}));
    }
  }

  Future<void> _setCurrent(Persona persona) async {
    final Story? story = _story;
    if (story == null) return;
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    try {
      runtime.stories.update(story.copyWith(
        personaId: persona.id,
        updatedAt: runtime.clock.nowUtc(),
      ));
      _load();
      _snack(s.t('experts.persona.nowCurrent', <String, Object?>{'name': persona.name}));
    } on Object catch (error) {
      if (!mounted) return;
      _snack(s.t('experts.error', <String, Object?>{'error': _errorText(error)}));
    }
  }

  Future<void> _delete(Persona persona) async {
    final AppStrings s = ref.read(stringsProvider);
    final bool isCurrent = persona.id == _story?.personaId;
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        content: Text(isCurrent
            ? s['experts.persona.deleteCurrentConfirm']
            : s['experts.persona.deleteConfirm']),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['common.delete']),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final AppRuntime runtime = ref.read(runtimeProvider);
    try {
      runtime.worlds.deletePersona(persona.id);
      _load();
      _snack(s['experts.deleted']);
    } on Object catch (error) {
      if (!mounted) return;
      _snack(s.t('experts.error', <String, Object?>{'error': _errorText(error)}));
    }
  }

  // -------------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final String? currentId = _story?.personaId;

    return Scaffold(
      appBar: AppBar(
        title: Text(s['experts.persona.title']),
        actions: <Widget>[
          IconButton(
            tooltip: s['experts.persona.add'],
            icon: const Icon(Icons.add),
            onPressed: _world == null ? null : () => _edit(),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _world == null ? null : () => _edit(),
        icon: const Icon(Icons.add),
        label: Text(s['experts.persona.add']),
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 96),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Text(
              s['experts.persona.hint'],
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          if (_world != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
              child: Text(
                s.t('experts.persona.worldLine', <String, Object?>{
                  'world': _world?.title ?? '',
                  'n': _personas.length,
                }),
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary),
              ),
            ),
          if (_personas.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 24, 16, 24),
              child: Text(s['experts.persona.empty'], style: theme.textTheme.bodyMedium),
            ),
          for (final Persona persona in _personas)
            _buildCard(s, theme, scheme, persona, persona.id == currentId),
        ],
      ),
    );
  }

  Widget _buildCard(
    AppStrings s,
    ThemeData theme,
    ColorScheme scheme,
    Persona persona,
    bool isCurrent,
  ) {
    return Card(
      shape: isCurrent
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(color: scheme.primary.withValues(alpha: 0.8), width: 1.4),
            )
          : null,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 6, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    persona.name.isEmpty ? '—' : persona.name,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: isCurrent ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
                if (isCurrent)
                  _PersonaBadge(
                    label: s['experts.persona.current'],
                    color: scheme.primary,
                  ),
                if (persona.pronouns.isNotEmpty)
                  _PersonaBadge(label: persona.pronouns, color: scheme.tertiary),
                PopupMenuButton<String>(
                  onSelected: (String value) {
                    switch (value) {
                      case 'current':
                        _setCurrent(persona);
                      case 'edit':
                        _edit(existing: persona);
                      case 'delete':
                        _delete(persona);
                    }
                  },
                  itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                    PopupMenuItem<String>(
                      value: 'current',
                      enabled: !isCurrent,
                      child: Text(s['experts.persona.setCurrent']),
                    ),
                    PopupMenuItem<String>(
                      value: 'edit',
                      child: Text(s['experts.persona.edit']),
                    ),
                    PopupMenuItem<String>(
                      value: 'delete',
                      child: Text(s['common.delete']),
                    ),
                  ],
                ),
              ],
            ),
            if (persona.description.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Text(
                  persona.description,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall,
                ),
              ),
            if (persona.appearance.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(right: 8, top: 4),
                child: Text(
                  '${s['experts.persona.appearance']}: ${persona.appearance}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
            if (persona.speechStyle.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(right: 8, top: 4),
                child: Text(
                  '${s['experts.persona.speechStyle']}: ${persona.speechStyle}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.secondary),
                ),
              ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: isCurrent
                  ? Text(
                      s['experts.persona.isCurrent'],
                      style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary),
                    )
                  : TextButton.icon(
                      onPressed: () => _setCurrent(persona),
                      icon: const Icon(Icons.person_outline, size: 18),
                      label: Text(s['experts.persona.setCurrent']),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PersonaBadge extends StatelessWidget {
  const _PersonaBadge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(right: 6),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        border: Border.all(color: color.withValues(alpha: 0.6)),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: color),
      ),
    );
  }
}
