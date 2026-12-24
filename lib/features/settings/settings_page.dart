import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/providers.dart';
import '../../core/domain/common.dart' show EntityStatus;
import '../../core/domain/plugin.dart' show kPluginAppVersion;
import '../../core/domain/preset.dart';
import '../../core/domain/provider.dart';
import '../../core/domain/sampling.dart';
import '../../core/domain/story.dart';
import '../../core/domain/world.dart';
import '../../core/failures.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/authorization.dart' show sanitizeDestination;
import '../../core/services/preset_bridge.dart';
import '../../l10n/strings.dart';
import '../art/art_gallery_page.dart';
import '../import/preset_editor_page.dart';
import '../play/reading_settings_sheet.dart';
import '../play/status_bar.dart';
import 'plugins_page.dart';
import 'restore_backup_sheet.dart';

class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key, this.initialStoryId});

  /// Story the settings were opened from, so the story settings section and the
  /// grant matrix refer to the story the player is actually reading.
  final String? initialStoryId;

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  String? _storyId;
  String _storyQuery = '';

  @override
  void initState() {
    super.initState();
    _storyId = widget.initialStoryId;
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    // Rebuild whenever a mutation bumps the revision counter.
    ref.watch(dataRevisionProvider);
    final List<Story> allStories = runtime.stories.recent(limit: 2000, includeArchived: true);
    final List<Story> stories = _storyQuery.trim().isEmpty
        ? allStories
        : allStories
            .where((Story e) => e.title.toLowerCase().contains(_storyQuery.trim().toLowerCase()))
            .toList(growable: false);
    final List<ProviderProfile> providers = runtime.providers.all();
    final Story? story = stories.where((Story e) => e.id == _storyId).firstOrNull ??
        (stories.isEmpty ? null : stories.first);

    return Scaffold(
      appBar: AppBar(title: Text(s['settings.title'])),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 40),
        children: <Widget>[
          _SectionHeader(title: s['settings.language']),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: SegmentedButton<String>(
              segments: const <ButtonSegment<String>>[
                ButtonSegment<String>(value: 'zh', label: Text('中文')),
                ButtonSegment<String>(value: 'en', label: Text('English')),
              ],
              selected: <String>{ref.watch(localeProvider)},
              onSelectionChanged: (Set<String> value) {
                ref.read(runtimeProvider).settings.set('ui.locale', value.first);
                ref.read(localeProvider.notifier).state = value.first;
              },
            ),
          ),
          _SectionHeader(title: s['settings.providers']),
          if (providers.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                s['settings.noProvider'],
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          for (final ProviderProfile profile in providers)
            _ProviderTile(
              profile: profile,
              strings: s,
              onChanged: (ProviderProfile next) => _saveProvider(next),
              onDelete: () => _deleteProvider(profile),
              onTest: () => _testProvider(profile),
              onEdit: () => _editProvider(profile),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: OutlinedButton.icon(
              onPressed: () => _editProvider(null),
              icon: const Icon(Icons.add),
              label: Text(s['settings.addProvider']),
            ),
          ),
          _SectionHeader(title: s['settings.privacy']),
          if (stories.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(s['home.empty'], style: Theme.of(context).textTheme.bodySmall),
            )
          else
            Column(
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: TextField(
                    decoration: InputDecoration(
                      prefixIcon: const Icon(Icons.search, size: 18),
                      hintText: s['settings.storySearch'],
                    ),
                    onChanged: (String value) => setState(() => _storyQuery = value),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                  child: DropdownButtonFormField<String>(
                    initialValue: story?.id,
                    items: stories
                        .map((Story e) =>
                            DropdownMenuItem<String>(value: e.id, child: Text(e.title)))
                        .toList(growable: false),
                    onChanged: (String? v) => setState(() => _storyId = v),
                  ),
                ),
              ],
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Text(
              s['settings.privacyHint'],
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
          ),
          _SectionHeader(title: s['settings.privacyAdvanced']),
          SwitchListTile(
            dense: true,
            title: Text(s['settings.privacyStrict']),
            subtitle: Text(s['settings.privacyStrictHint']),
            value: runtime.settings.getBool('privacy.strict'),
            onChanged: (bool value) {
              runtime.settings.set('privacy.strict', value ? '1' : '0');
              ref.read(dataRevisionProvider.notifier).state++;
            },
          ),
          // Collapsed by default: the grant matrix is for audit work, not for
          // everyday reading, and showing four categories at once is noise.
          if (story != null)
            ExpansionTile(
              tilePadding: const EdgeInsets.symmetric(horizontal: 16),
              childrenPadding: const EdgeInsets.only(bottom: 8),
              title: Text(s['settings.privacyMatrix']),
              subtitle: Text(
                s['settings.privacyMatrixHint'],
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
              ),
              children: <Widget>[
                for (final DataCategory category in DataCategory.values)
                  // Nothing in the app calls vision models yet; showing the
                  // switch would offer a permission that has no effect.
                  if (category != DataCategory.vision)
                    for (final ProviderProfile profile in providers)
                      if (profile.enabled && _appliesTo(profile, category))
                        SwitchListTile(
                          dense: true,
                          title: Text(_categoryLabel(s, category)),
                          subtitle: Text(profile.name),
                          value: runtime.auth.isAllowed(story.id, profile.id, category),
                          onChanged: (bool value) {
                            runtime.auth.setGrant(
                              storyId: story.id,
                              providerId: profile.id,
                              category: category,
                              allowed: value,
                              at: runtime.clock.nowUtc(),
                            );
                            ref.read(dataRevisionProvider.notifier).state++;
                          },
                        ),
              ],
            ),
          if (story != null) ...<Widget>[
            _SectionHeader(title: s['settings.storySettings']),
            _StorySettingsSection(
              story: story,
              providers: providers,
              characters: runtime.worlds.characters(story.worldId),
              presets: runtime.presets.all(storyId: story.id),
              activePreset: runtime.presets.defaultFor(
                story.id,
                activePresetId: story.settings.activePresetId,
              ),
              strings: s,
              onApplyPresetSampling: (Preset preset) {
                final StorySettings next = applyPresetSamplingToSettings(
                  story.settings,
                  preset,
                );
                runtime.stories.updateSettings(story.id, next);
                ref.read(dataRevisionProvider.notifier).state++;
              },
              onEditProviderWindow: (ProviderProfile provider) => _editProviderWindow(provider, s),
              onChanged: (StorySettings settings) {
                runtime.stories.updateSettings(story.id, settings);
                ref.read(dataRevisionProvider.notifier).state++;
              },
            ),
          ],
          _SectionHeader(title: s['settings.plugins']),
          ListTile(
            leading: const Icon(Icons.extension_outlined),
            title: Text(s['plugin.title']),
            subtitle: Text(s['settings.pluginsHint']),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => openPluginsPage(context),
          ),
          _SectionHeader(title: s['settings.backup']),
          _BackupSection(strings: s),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                OutlinedButton.icon(
                  onPressed: () => showRestoreBackupSheet(context),
                  icon: const Icon(Icons.restore_page_outlined, size: 18),
                  label: Text(s['settings.restore']),
                ),
                const SizedBox(height: 4),
                Text(
                  s['settings.restoreHint'],
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                ),
              ],
            ),
          ),
          _SectionHeader(title: s['art.gallery']),
          SwitchListTile(
            dense: true,
            title: Text(s['settings.playHeaderArt']),
            subtitle: Text(s['settings.playHeaderArtHint']),
            value: runtime.settings.getBool('ui.playHeaderArt', fallback: true),
            onChanged: (bool value) {
              runtime.settings.set('ui.playHeaderArt', value ? '1' : '0');
              ref.read(dataRevisionProvider.notifier).state++;
            },
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                OutlinedButton.icon(
                  onPressed: () => openArtGallery(context, storyId: story?.id),
                  icon: const Icon(Icons.palette_outlined, size: 18),
                  label: Text(s['art.open']),
                ),
                const SizedBox(height: 4),
                Text(
                  s['art.hint'],
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                ),
              ],
            ),
          ),
          _SectionHeader(title: s['settings.about']),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(
              '${s.t('settings.aboutVersion', <String, Object?>{'version': kPluginAppVersion})}\n'
              '${s['settings.aboutBody']}',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(height: 1.6),
            ),
          ),
        ],
      ),
    );
  }

  /// Image providers only ever see image prompts and reference bytes; text
  /// providers never do.
  bool _appliesTo(ProviderProfile profile, DataCategory category) {
    return category == DataCategory.imagePrompt || category == DataCategory.imageInput
        ? profile.kind.isImageKind
        : profile.kind.isTextKind;
  }

  String _categoryLabel(AppStrings s, DataCategory category) {
    switch (category) {
      case DataCategory.chat:
        return s['privacy.chat'];
      case DataCategory.memory:
        return s['privacy.memory'];
      case DataCategory.vision:
        return s['privacy.vision'];
      case DataCategory.imagePrompt:
        return s['privacy.imagePrompt'];
      case DataCategory.imageInput:
        return s['privacy.imageInput'];
    }
  }

  void _saveProvider(ProviderProfile profile) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    runtime.providers.upsert(profile, at: runtime.clock.nowUtc());
    ref.read(dataRevisionProvider.notifier).state++;
  }

  Future<void> _editProviderWindow(ProviderProfile provider, AppStrings s) async {
    final TextEditingController controller =
        TextEditingController(text: '${provider.contextWindow}');
    final String? raw = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['settings.editProviderWindowTitle']),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(labelText: s['settings.contextWindowLabel']),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: Text(s['common.save']),
          ),
        ],
      ),
    );
    controller.dispose();
    if (raw == null || !mounted) return;
    final int? parsed = int.tryParse(raw.trim());
    if (parsed == null || parsed < 256) return;
    _saveProvider(provider.copyWith(contextWindow: parsed));
  }

  void _deleteProvider(ProviderProfile profile) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    runtime.providers.delete(profile.id);
    ref.read(dataRevisionProvider.notifier).state++;
  }

  Future<void> _testProvider(ProviderProfile profile) async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    if (!profile.enabled) {
      messenger.showSnackBar(SnackBar(content: Text(s['settings.testDisabled'])));
      return;
    }
    final List<Story> stories = runtime.stories.recent(limit: 500);
    final Story? story = _storyId == null
        ? (stories.isEmpty ? null : stories.first)
        : stories.where((Story e) => e.id == _storyId).firstOrNull;
    if (story == null) {
      messenger.showSnackBar(SnackBar(content: Text(s['settings.testNeedsStory'])));
      return;
    }
    // Probing still sends the key to the destination, so a test is an outbound
    // request like any other: same grant, same audit row.
    final DataCategory category =
        profile.kind.isImageKind ? DataCategory.imagePrompt : DataCategory.chat;
    try {
      runtime.auth.assertAllowed(
        storyId: story.id,
        providerId: profile.id,
        category: category,
      );
    } on AuthorizationException {
      messenger.showSnackBar(SnackBar(content: Text(s['settings.testNeedsGrant'])));
      return;
    }
    runtime.auth.record(
      id: runtime.newId(),
      storyId: story.id,
      providerId: profile.id,
      category: category,
      destination: sanitizeDestination(profile.baseUrl),
      model: profile.defaultModel,
      estimatedTokens: 0,
      at: runtime.clock.nowUtc(),
    );
    try {
      final bool ok = profile.kind.isImageKind
          ? await runtime.imageAdapter(profile).ping()
          : await runtime.textAdapter(profile).ping();
      runtime.providers.markChecked(profile.id, ok, runtime.clock.nowUtc());
      ref.read(dataRevisionProvider.notifier).state++;
      messenger.showSnackBar(
        SnackBar(content: Text(s.t('settings.testResult', <String, Object?>{'ok': '$ok'}))),
      );
    } on AppException catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  Future<void> _editProvider(ProviderProfile? existing) async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final TextEditingController name =
        TextEditingController(text: existing?.name ?? s['settings.defaultName']);
    final TextEditingController baseUrl =
        TextEditingController(text: existing?.baseUrl ?? 'https://api.openai.com/v1');
    final TextEditingController model =
        TextEditingController(text: existing?.defaultModel ?? 'gpt-4o-mini');
    final TextEditingController key = TextEditingController();
    final TextEditingController window =
        TextEditingController(text: '${existing?.contextWindow ?? 8000}');
    ProviderKind kind = existing?.kind ?? ProviderKind.openAiCompatible;
    ProviderCapabilities capabilities =
        existing?.capabilities ?? ProviderCapabilities.forKind(kind);
    // Plain HTTP to a non-loopback host exposes the API key and chat text.
    bool httpWarning = _insecureHttp(baseUrl.text);
    ComfyConfig comfy = existing?.comfy ?? const ComfyConfig();
    final _WorkflowInfo? initialWorkflow = _workflowInfo(comfy.workflowJson);
    String workflowNote = initialWorkflow == null
        ? s['settings.workflowMissing']
        : s.t('settings.workflowNodes', <String, Object?>{
            'n': initialWorkflow.nodeCount,
            'titles': initialWorkflow.titles.take(6).join(', '),
          });

    /// Persist immediately for an existing provider, so the illustration sheet
    /// can use the workflow without a second trip through the dialog.
    void applyWorkflow(ComfyConfig next) {
      if (existing == null) return;
      final DateTime at = runtime.clock.nowUtc();
      runtime.providers.upsert(
        existing.copyWith(comfy: next, updatedAt: at),
        at: at,
      );
      ref.read(dataRevisionProvider.notifier).state++;
    }

    final bool? saved = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setLocal) => AlertDialog(
          title: Text(existing == null ? s['settings.addProvider'] : s['settings.editProvider']),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                DropdownButtonFormField<ProviderKind>(
                  initialValue: kind,
                  decoration: InputDecoration(labelText: s['settings.kind']),
                  items: ProviderKind.values
                      .map((ProviderKind k) => DropdownMenuItem<ProviderKind>(
                            value: k,
                            child: Text(_kindLabel(s, k)),
                          ))
                      .toList(growable: false),
                  onChanged: (ProviderKind? value) {
                    if (value == null) return;
                    setLocal(() {
                      final String previousBase = kind.defaultBaseUrl ?? '';
                      final String previousModel = kind.suggestedModel;
                      kind = value;
                      // A different wire protocol has different real abilities;
                      // keeping the old flags would claim img2img on a text API.
                      capabilities = ProviderCapabilities.forKind(value);
                      final String nextBase = kind.defaultBaseUrl ??
                          (kind == ProviderKind.comfyUi ? 'http://127.0.0.1:8188' : '');
                      final String current = baseUrl.text.trim();
                      if (current.isEmpty ||
                          current == previousBase ||
                          current == 'https://api.openai.com/v1') {
                        baseUrl.text = nextBase;
                      }
                      final String currentModel = model.text.trim();
                      if (currentModel.isEmpty || currentModel == previousModel) {
                        model.text = kind.suggestedModel;
                      }
                      httpWarning = _insecureHttp(baseUrl.text);
                    });
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                    controller: name, decoration: InputDecoration(labelText: s['settings.name'])),
                const SizedBox(height: 10),
                TextField(
                  controller: baseUrl,
                  decoration: InputDecoration(labelText: s['settings.baseUrl']),
                  onChanged: (String value) => setLocal(() => httpWarning = _insecureHttp(value)),
                ),
                if (httpWarning)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        s['settings.httpWarning'],
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              color: Theme.of(context).colorScheme.error,
                            ),
                      ),
                    ),
                  ),
                if (kind == ProviderKind.comfyUi) ...<Widget>[
                  const SizedBox(height: 10),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      workflowNote,
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: <Widget>[
                      OutlinedButton.icon(
                        onPressed: () async {
                          final _WorkflowInfo? info = await _importWorkflowFile();
                          if (!context.mounted) return;
                          if (info == null) {
                            setLocal(() => workflowNote = s['settings.workflowInvalid']);
                            return;
                          }
                          final ComfyConfig next = _withWorkflow(comfy, info.raw);
                          applyWorkflow(next);
                          setLocal(() {
                            comfy = next;
                            workflowNote = s.t('settings.workflowNodes', <String, Object?>{
                              'n': info.nodeCount,
                              'titles': info.titles.take(6).join(', '),
                            });
                          });
                        },
                        icon: const Icon(Icons.upload_file, size: 18),
                        label: Text(s['settings.importWorkflow']),
                      ),
                      OutlinedButton.icon(
                        onPressed: () async {
                          final _WorkflowInfo? info = await _bundledWorkflow();
                          if (!context.mounted) return;
                          if (info == null) {
                            setLocal(() => workflowNote = s['settings.workflowInvalid']);
                            return;
                          }
                          final ComfyConfig next = _withWorkflow(comfy, info.raw);
                          applyWorkflow(next);
                          setLocal(() {
                            comfy = next;
                            workflowNote = s.t('settings.workflowNodes', <String, Object?>{
                              'n': info.nodeCount,
                              'titles': info.titles.take(6).join(', '),
                            });
                          });
                        },
                        icon: const Icon(Icons.inventory_2_outlined, size: 18),
                        label: Text(s['settings.importTemplate']),
                      ),
                    ],
                  ),
                ] else ...<Widget>[
                  const SizedBox(height: 10),
                  TextField(
                      controller: model,
                      decoration: InputDecoration(labelText: s['settings.model'])),
                  if (kind.isTextKind) ...<Widget>[
                    const SizedBox(height: 10),
                    TextField(
                      controller: window,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(labelText: s['settings.contextWindow']),
                    ),
                  ],
                  const SizedBox(height: 10),
                  TextField(
                    controller: key,
                    obscureText: true,
                    decoration: InputDecoration(
                      labelText: s['settings.apiKey'],
                      helperText: s['settings.apiKeyHint'],
                    ),
                  ),
                  if (kind.isImageKind) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(
                      s['settings.imageKindHint'],
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                    const SizedBox(height: 6),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(s['settings.cap.negative']),
                      value: capabilities.negativePrompt,
                      onChanged: (bool value) => setLocal(
                          () => capabilities = capabilities.copyWith(negativePrompt: value)),
                    ),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(s['settings.cap.seed']),
                      value: capabilities.seedControl,
                      onChanged: (bool value) =>
                          setLocal(() => capabilities = capabilities.copyWith(seedControl: value)),
                    ),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(s['settings.cap.size']),
                      value: capabilities.sizeControl,
                      onChanged: (bool value) =>
                          setLocal(() => capabilities = capabilities.copyWith(sizeControl: value)),
                    ),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(s['settings.cap.img2img']),
                      subtitle: Text(s['settings.cap.img2imgHint']),
                      value: capabilities.imageToImage,
                      onChanged: (bool value) => setLocal(() {
                        capabilities = capabilities.copyWith(
                          imageToImage: value,
                          characterReference: value ? capabilities.characterReference : false,
                          maxReferenceImages: value
                              ? (capabilities.maxReferenceImages == 0
                                  ? 1
                                  : capabilities.maxReferenceImages)
                              : 0,
                        );
                      }),
                    ),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(s['settings.cap.charRef']),
                      value: capabilities.characterReference,
                      onChanged: capabilities.imageToImage
                          ? (bool value) => setLocal(
                              () => capabilities = capabilities.copyWith(characterReference: value))
                          : null,
                    ),
                    DropdownButtonFormField<int>(
                      initialValue: capabilities.maxReferenceImages.clamp(0, 4),
                      decoration: InputDecoration(labelText: s['settings.cap.maxRefs']),
                      items: <DropdownMenuItem<int>>[
                        for (int i = 0; i <= 4; i += 1)
                          DropdownMenuItem<int>(value: i, child: Text('$i')),
                      ],
                      onChanged: (int? value) => setLocal(() {
                        capabilities = capabilities.copyWith(
                          maxReferenceImages: value ?? 0,
                          imageToImage: (value ?? 0) > 0 ? capabilities.imageToImage : false,
                        );
                      }),
                    ),
                  ],
                  if (kind.isTextKind) ...<Widget>[
                    const SizedBox(height: 8),
                    ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      title: Text(s['settings.samplingCaps']),
                      subtitle: Text(
                        s['settings.samplingCapsHint'],
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                      childrenPadding: const EdgeInsets.only(bottom: 4),
                      children: <Widget>[
                        SwitchListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(s['settings.cap.temperature']),
                          value: capabilities.temperature,
                          onChanged: (bool value) => setLocal(
                            () => capabilities = capabilities.copyWith(temperature: value),
                          ),
                        ),
                        SwitchListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(s['settings.cap.topP']),
                          value: capabilities.topP,
                          onChanged: (bool value) => setLocal(
                            () => capabilities = capabilities.copyWith(topP: value),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: DropdownButtonFormField<double>(
                            initialValue: capabilities.maxTemperature == 1.0 ? 1.0 : 2.0,
                            decoration: InputDecoration(
                              labelText: s['settings.cap.maxTemperature'],
                            ),
                            items: const <DropdownMenuItem<double>>[
                              DropdownMenuItem<double>(value: 1.0, child: Text('1.0')),
                              DropdownMenuItem<double>(value: 2.0, child: Text('2.0')),
                            ],
                            onChanged: (double? value) => setLocal(
                              () => capabilities = capabilities.copyWith(
                                maxTemperature: value ?? 2.0,
                              ),
                            ),
                          ),
                        ),
                        SwitchListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(s['settings.cap.frequencyPenalty']),
                          value: capabilities.frequencyPenalty,
                          onChanged: (bool value) => setLocal(
                            () => capabilities = capabilities.copyWith(frequencyPenalty: value),
                          ),
                        ),
                        SwitchListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(s['settings.cap.presencePenalty']),
                          value: capabilities.presencePenalty,
                          onChanged: (bool value) => setLocal(
                            () => capabilities = capabilities.copyWith(presencePenalty: value),
                          ),
                        ),
                        if (kind == ProviderKind.openAiCompatible)
                          SwitchListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            title: Text(s['settings.cap.minP']),
                            subtitle: Text(s['settings.cap.minPHint']),
                            value: capabilities.minP,
                            onChanged: (bool value) => setLocal(
                              () => capabilities = capabilities.copyWith(minP: value),
                            ),
                          ),
                        SwitchListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(s['settings.cap.stopSequences']),
                          value: capabilities.stopSequences,
                          onChanged: (bool value) => setLocal(
                            () => capabilities = capabilities.copyWith(stopSequences: value),
                          ),
                        ),
                        if (kind == ProviderKind.openAiCompatible)
                          SwitchListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            title: Text(s['settings.cap.maxCompletionTokens']),
                            subtitle: Text(s['settings.cap.maxCompletionTokensHint']),
                            value: capabilities.maxCompletionTokens,
                            onChanged: (bool value) => setLocal(
                              () =>
                                  capabilities = capabilities.copyWith(maxCompletionTokens: value),
                            ),
                          ),
                      ],
                    ),
                  ],
                ],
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
      ),
    );

    if (saved != true) return;
    final DateTime now = runtime.clock.nowUtc();
    final String id = existing?.id ?? runtime.newId();
    final String secretRef = existing?.secretRef ?? 'provider/$id/apiKey';
    if (key.text.trim().isNotEmpty) {
      await runtime.secrets.write(secretRef, key.text.trim());
    }
    final String fallbackBaseUrl =
        kind.defaultBaseUrl ?? (kind == ProviderKind.comfyUi ? 'http://127.0.0.1:8188' : '');
    // Editing must not silently reset advanced configuration. `copyWith` keeps
    // extraHeaders, timeouts, retries, ComfyUI config and check state; a new
    // provider starts from kind-appropriate defaults.
    final ProviderProfile profile = existing != null && existing.kind == kind
        ? existing.copyWith(
            name: name.text.trim().isEmpty ? existing.name : name.text.trim(),
            baseUrl: baseUrl.text.trim().isEmpty ? fallbackBaseUrl : baseUrl.text.trim(),
            defaultModel: kind == ProviderKind.comfyUi ? '' : model.text.trim(),
            models: kind == ProviderKind.comfyUi ? const <String>[] : <String>[model.text.trim()],
            contextWindow: int.tryParse(window.text.trim()) ?? existing.contextWindow,
            comfy: comfy,
            capabilities: capabilities,
            updatedAt: now,
          )
        : ProviderProfile(
            id: id,
            name: name.text.trim().isEmpty ? s['settings.defaultName'] : name.text.trim(),
            kind: kind,
            baseUrl: baseUrl.text.trim().isEmpty ? fallbackBaseUrl : baseUrl.text.trim(),
            secretRef: secretRef,
            defaultModel: kind == ProviderKind.comfyUi ? '' : model.text.trim(),
            models: kind == ProviderKind.comfyUi ? const <String>[] : <String>[model.text.trim()],
            contextWindow: int.tryParse(window.text.trim()) ?? 8000,
            enabled: existing?.enabled ?? true,
            comfy: comfy,
            capabilities: capabilities,
            createdAt: existing?.createdAt ?? now,
            updatedAt: now,
          );
    runtime.providers.upsert(profile, at: now);
    ref.read(dataRevisionProvider.notifier).state++;
  }
}

String _kindLabel(AppStrings s, ProviderKind kind) => switch (kind) {
      ProviderKind.openAiCompatible => s['settings.kindText'],
      ProviderKind.comfyUi => s['settings.kindComfy'],
      ProviderKind.anthropic => s['settings.kindAnthropic'],
      ProviderKind.gemini => s['settings.kindGemini'],
      ProviderKind.openAiImage => s['settings.kindOpenAiImage'],
      ProviderKind.stability => s['settings.kindStability'],
      ProviderKind.volcanoArk => s['settings.kindVolcano'],
    };

/// True for `http://` URLs that leave the device: loopback (a local ComfyUI or
/// proxy) is fine, everything else sends the API key in clear text.
bool _insecureHttp(String url) {
  final Uri? uri = Uri.tryParse(url.trim());
  if (uri == null || uri.scheme != 'http') return false;
  final String host = uri.host;
  return host != 'localhost' && host != '127.0.0.1' && host != '::1';
}

class _ProviderTile extends StatelessWidget {
  const _ProviderTile({
    required this.profile,
    required this.strings,
    required this.onChanged,
    required this.onDelete,
    required this.onTest,
    required this.onEdit,
  });

  final ProviderProfile profile;
  final AppStrings strings;
  final ValueChanged<ProviderProfile> onChanged;
  final VoidCallback onDelete;
  final Future<void> Function() onTest;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final String status = profile.lastCheckOk == null
        ? strings['settings.untested']
        : (profile.lastCheckOk! ? strings['settings.ok'] : strings['settings.failed']);
    return ListTile(
      title: Text(profile.name),
      subtitle: Text(
        '${_kindLabel(strings, profile.kind)} · ${profile.baseUrl}\n'
        '${profile.defaultModel} · $status',
        style: Theme.of(context).textTheme.labelSmall,
      ),
      isThreeLine: true,
      onTap: onEdit,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Switch(
            value: profile.enabled,
            onChanged: (bool value) => onChanged(profile.copyWith(enabled: value)),
          ),
          PopupMenuButton<String>(
            tooltip: strings['home.more'],
            onSelected: (String value) {
              switch (value) {
                case 'test':
                  onTest();
                case 'edit':
                  onEdit();
                case 'delete':
                  onDelete();
              }
            },
            itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
              PopupMenuItem<String>(
                value: 'test',
                enabled: profile.enabled,
                child: Text(strings['settings.test']),
              ),
              PopupMenuItem<String>(value: 'edit', child: Text(strings['common.edit'])),
              PopupMenuItem<String>(
                value: 'delete',
                child: Text(
                  strings['common.delete'],
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _StorySettingsSection extends StatefulWidget {
  const _StorySettingsSection({
    required this.story,
    required this.providers,
    required this.characters,
    required this.presets,
    required this.activePreset,
    required this.strings,
    required this.onApplyPresetSampling,
    required this.onEditProviderWindow,
    required this.onChanged,
  });

  final Story story;
  final List<ProviderProfile> providers;
  final List<Character> characters;
  final List<Preset> presets;
  final Preset? activePreset;
  final AppStrings strings;
  final ValueChanged<Preset> onApplyPresetSampling;
  final ValueChanged<ProviderProfile> onEditProviderWindow;
  final ValueChanged<StorySettings> onChanged;

  @override
  State<_StorySettingsSection> createState() => _StorySettingsSectionState();
}

class _StorySettingsSectionState extends State<_StorySettingsSection> {
  late StorySettings _settings;
  late String _syncKey;

  static String _encode(StorySettings settings) => jsonEncode(settings.toJson());

  @override
  void initState() {
    super.initState();
    _settings = widget.story.settings;
    _syncKey = _encode(_settings);
  }

  @override
  void didUpdateWidget(covariant _StorySettingsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    final String incoming = _encode(widget.story.settings);
    // Adopt changes made elsewhere (reading sheet, import, restore) while
    // keeping an in-progress slider drag alive until its own commit lands.
    if (incoming != _syncKey && incoming != _encode(_settings)) {
      _settings = widget.story.settings;
    }
    _syncKey = incoming;
  }

  /// Drag feedback only: no SQLite transaction per pointer move.
  void _preview(StorySettings next) => setState(() => _settings = next);

  void _commit(StorySettings next) {
    final bool samplingEdited = next.temperature != _settings.temperature ||
        next.topP != _settings.topP ||
        next.frequencyPenalty != _settings.frequencyPenalty ||
        next.presencePenalty != _settings.presencePenalty ||
        next.minP != _settings.minP ||
        next.maxOutputTokens != _settings.maxOutputTokens;
    final StorySettings effective =
        samplingEdited ? next.copyWith(samplingSourceLabel: 'manual') : next;
    setState(() => _settings = effective);
    _syncKey = _encode(effective);
    widget.onChanged(effective);
  }

  Future<void> _editModelOverride({
    required String title,
    required String? current,
    required AppStrings strings,
    required String hint,
    required void Function(String? value) apply,
  }) async {
    final TextEditingController controller = TextEditingController(text: current ?? '');
    final String? next = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(labelText: hint),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(strings['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: Text(strings['common.save']),
          ),
        ],
      ),
    );
    controller.dispose();
    if (next == null || !mounted) return;
    final String trimmed = next.trim();
    apply(trimmed.isEmpty ? null : trimmed);
  }

  Future<void> _editStopSequences(AppStrings strings) async {
    final TextEditingController controller =
        TextEditingController(text: _settings.stopSequences.join('\n'));
    final String? next = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(strings['settings.stopSequences']),
        content: TextField(
          controller: controller,
          autofocus: true,
          minLines: 3,
          maxLines: 6,
          decoration: InputDecoration(
            hintText: strings['settings.stopDialogHint'],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(strings['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: Text(strings['common.save']),
          ),
        ],
      ),
    );
    controller.dispose();
    if (next == null || !mounted) return;
    final List<String> lines = next
        .split(RegExp(r'[\r\n]+'))
        .map((String line) => line.trim().replaceAll(r'\n', '\n').replaceAll(r'\t', '\t'))
        .where((String line) => line.isNotEmpty)
        .toSet()
        .take(SamplingPlan.maxStopSequences)
        .toList(growable: false);
    _commit(_settings.copyWith(stopSequences: lines));
  }

  String _fieldLabel(AppStrings strings, SamplingField field) => switch (field) {
        SamplingField.temperature => strings['sampling.field.temperature'],
        SamplingField.topP => strings['sampling.field.topP'],
        SamplingField.frequencyPenalty => strings['sampling.field.frequencyPenalty'],
        SamplingField.presencePenalty => strings['sampling.field.presencePenalty'],
        SamplingField.minP => strings['sampling.field.minP'],
        SamplingField.stopSequences => strings['sampling.field.stopSequences'],
        SamplingField.maxOutputTokens => strings['sampling.field.maxOutputTokens'],
      };

  String _fieldValueLabel(AppStrings strings, SamplingField field, SamplingPlan plan) {
    switch (field) {
      case SamplingField.temperature:
        return plan.temperature.toStringAsFixed(2);
      case SamplingField.topP:
        return plan.topP.toStringAsFixed(2);
      case SamplingField.frequencyPenalty:
        return (plan.frequencyPenalty ?? _settings.frequencyPenalty).toStringAsFixed(2);
      case SamplingField.presencePenalty:
        return (plan.presencePenalty ?? _settings.presencePenalty).toStringAsFixed(2);
      case SamplingField.minP:
        return (plan.minP ?? _settings.minP).toStringAsFixed(2);
      case SamplingField.stopSequences:
        return '${SamplingPlan.maxStopSequences}';
      case SamplingField.maxOutputTokens:
        return '${plan.maxTokens}';
    }
  }

  List<String> _samplingNotes(AppStrings strings, SamplingPlan plan) {
    final List<String> notes = <String>[];
    final List<String> disabledLabels = <String>[
      for (final SamplingField field in SamplingField.values)
        if (plan.disabled.contains(field) && !plan.ignored.contains(field))
          _fieldLabel(strings, field),
    ];
    if (disabledLabels.isNotEmpty) {
      notes.add(strings.t('sampling.note.disabledSummary', <String, Object?>{
        'fields': disabledLabels.join(' / '),
      }));
    }
    for (final SamplingField field in plan.ignored) {
      notes.add(strings.t('sampling.note.ignored', <String, Object?>{
        'field': _fieldLabel(strings, field),
      }));
    }
    for (final SamplingField field in plan.clamped) {
      if (plan.ignored.contains(field)) continue;
      if (field == SamplingField.stopSequences) {
        notes.add(strings.t('sampling.note.stopTrimmed', <String, Object?>{
          'n': SamplingPlan.maxStopSequences,
        }));
      } else if (field == SamplingField.temperature) {
        notes.add(strings.t('sampling.note.clampedTemp', <String, Object?>{
          'value': plan.temperature.toStringAsFixed(2),
        }));
      } else {
        notes.add(strings.t('sampling.note.clamped', <String, Object?>{
          'field': _fieldLabel(strings, field),
          'value': _fieldValueLabel(strings, field, plan),
        }));
      }
    }
    return notes;
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings strings = widget.strings;
    final StorySettings settings = _settings;
    final List<ProviderProfile> textProviders = widget.providers
        .where((ProviderProfile e) => e.kind.isTextKind && e.capabilities.text)
        .toList(growable: false);
    final List<ProviderProfile> utilityProviders =
        textProviders.where((ProviderProfile e) => e.enabled).toList(growable: false);
    final ProviderProfile? selectedUtility = utilityProviders
        .where((ProviderProfile p) => p.id == settings.utilityProviderId)
        .firstOrNull;
    final ProviderProfile? boundProvider = settings.providerId == null
        ? null
        : textProviders.where((ProviderProfile e) => e.id == settings.providerId).firstOrNull;
    final String? selectedProvider = boundProvider?.id;
    ProviderProfile? effectiveProvider;
    if (boundProvider != null && boundProvider.enabled) {
      effectiveProvider = boundProvider;
    }
    effectiveProvider ??= textProviders.where((ProviderProfile p) => p.enabled).firstOrNull;
    final bool boundUnavailable = boundProvider != null && !boundProvider.enabled;
    final SamplingPlan plan = SamplingPlan.resolve(
      settings: settings,
      caps: effectiveProvider?.capabilities ?? const ProviderCapabilities(),
    );
    final double rawMaxTemperature = effectiveProvider?.capabilities.maxTemperature ?? 2.0;
    final double maxTemperature = rawMaxTemperature > 0 ? rawMaxTemperature : 2.0;
    final List<String> samplingNotes = <String>[
      if (boundUnavailable)
        strings.t('sampling.note.providerDisabled', <String, Object?>{
          'name': boundProvider.name,
          'fallback': effectiveProvider?.name ?? '—',
        }),
      if (settings.useUtilityModel && utilityProviders.isNotEmpty && selectedUtility == null)
        strings['sampling.note.utilityFallback'],
      ..._samplingNotes(strings, plan),
    ];
    final int effectiveWindow = effectiveProvider == null
        ? settings.maxContextTokens
        : SamplingPlan.resolveContextBudget(
            settings,
            providerContextWindow: effectiveProvider.contextWindow,
          );
    final int effectiveReserved = SamplingPlan.effectiveReservedOutputTokens(settings);
    final String sourceTag = settings.samplingSourceLabel;
    final String presetLabelKey;
    if (sourceTag.startsWith('preset:')) {
      final String name = (settings.samplingPresetSnapshot['presetName'] as String?) ??
          (widget.activePreset?.name ?? sourceTag);
      presetLabelKey = strings.t('sampling.source.fromPreset', <String, Object?>{'name': name});
    } else if (sourceTag == 'manual') {
      presetLabelKey = strings['sampling.source.manual'];
    } else {
      presetLabelKey = strings['sampling.source.default'];
    }
    final List<int> depthOptions = <int>{0, 1, 2, 3, 4, 6, 8, 12, settings.authorNoteDepth}.toList()
      ..sort();
    final List<int> authorNoteDepthOptions = depthOptions;
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: DropdownButtonFormField<PromptMode>(
            initialValue: settings.promptMode,
            decoration: InputDecoration(
              labelText: strings['settings.promptMode'],
              helperText: strings['settings.promptModeHint'],
            ),
            items: <DropdownMenuItem<PromptMode>>[
              DropdownMenuItem<PromptMode>(
                value: PromptMode.tavernCompat,
                child: Text(strings['settings.promptMode.tavernCompat']),
              ),
              DropdownMenuItem<PromptMode>(
                value: PromptMode.asterEnhanced,
                child: Text(strings['settings.promptMode.asterEnhanced']),
              ),
            ],
            onChanged: (PromptMode? value) {
              if (value != null) _commit(settings.copyWith(promptMode: value));
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: DropdownButtonFormField<String>(
            initialValue:
                settings.cardSystemPromptMode == 'replaceMain' ? 'replaceMain' : 'mergeWithMain',
            decoration: InputDecoration(labelText: strings['settings.cardSystemPromptMode']),
            items: <DropdownMenuItem<String>>[
              DropdownMenuItem<String>(
                value: 'mergeWithMain',
                child: Text(strings['settings.cardSystemPromptMode.merge']),
              ),
              DropdownMenuItem<String>(
                value: 'replaceMain',
                child: Text(strings['settings.cardSystemPromptMode.replace']),
              ),
            ],
            onChanged: (String? value) {
              if (value != null) _commit(settings.copyWith(cardSystemPromptMode: value));
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: DropdownButtonFormField<String>(
            initialValue: <String>['system', 'user', 'assistant'].contains(settings.authorNoteRole)
                ? settings.authorNoteRole
                : 'system',
            decoration: InputDecoration(labelText: strings['settings.authorNoteRole']),
            items: <String>['system', 'user', 'assistant']
                .map((String r) => DropdownMenuItem<String>(value: r, child: Text(r)))
                .toList(),
            onChanged: (String? value) {
              if (value != null) _commit(settings.copyWith(authorNoteRole: value));
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: DropdownButtonFormField<int>(
            initialValue: authorNoteDepthOptions.contains(settings.authorNoteDepth)
                ? settings.authorNoteDepth
                : 4,
            decoration: InputDecoration(labelText: strings['settings.authorNoteDepth']),
            items: <DropdownMenuItem<int>>[
              for (final int d in authorNoteDepthOptions)
                DropdownMenuItem<int>(value: d, child: Text('$d')),
            ],
            onChanged: (int? value) {
              if (value != null) _commit(settings.copyWith(authorNoteDepth: value));
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: DropdownButtonFormField<String>(
            initialValue:
                <String>{'mapAssistant', 'nativeOnly', 'off'}.contains(settings.prefillPolicy)
                    ? settings.prefillPolicy
                    : 'mapAssistant',
            decoration: InputDecoration(
              labelText: strings['settings.prefillPolicy'],
              helperText: strings['settings.prefillPolicyHint'],
            ),
            items: <DropdownMenuItem<String>>[
              DropdownMenuItem<String>(
                value: 'mapAssistant',
                child: Text(strings['settings.prefillPolicy.map']),
              ),
              DropdownMenuItem<String>(
                value: 'nativeOnly',
                child: Text(strings['settings.prefillPolicy.native']),
              ),
              DropdownMenuItem<String>(
                value: 'off',
                child: Text(strings['settings.prefillPolicy.off']),
              ),
            ],
            onChanged: (String? value) {
              if (value != null) _commit(settings.copyWith(prefillPolicy: value));
            },
          ),
        ),
        if (settings.activePresetId != null || widget.presets.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: DropdownButtonFormField<String?>(
              initialValue: widget.presets.any((Preset p) =>
                      p.id == settings.activePresetId &&
                      (p.storyId == null || p.storyId == widget.story.id))
                  ? settings.activePresetId
                  : null,
              isExpanded: true,
              decoration: InputDecoration(labelText: strings['settings.activePresetLabel']),
              items: <DropdownMenuItem<String?>>[
                DropdownMenuItem<String?>(
                  value: null,
                  child: Text(strings['settings.followDefaultPresetRule']),
                ),
                for (final Preset p in widget.presets)
                  if (p.storyId == null || p.storyId == widget.story.id)
                    DropdownMenuItem<String?>(value: p.id, child: Text(p.name)),
              ],
              onChanged: (String? value) => _commit(value == null
                  ? settings.copyWith(clearActivePresetId: true)
                  : settings.copyWith(activePresetId: value)),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(minimumSize: const Size(44, 44)),
              onPressed: () => openPresetEditor(context, storyId: widget.story.id),
              icon: const Icon(Icons.list_alt_outlined, size: 18),
              label: Text(strings['settings.openPresetEditor']),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
          child: DropdownButtonFormField<ContextBudgetMode>(
            initialValue: settings.contextMode,
            isDense: true,
            decoration: InputDecoration(
              labelText: strings['settings.contextMode'],
              helperText: strings['settings.contextModeHint'],
            ),
            items: <DropdownMenuItem<ContextBudgetMode>>[
              DropdownMenuItem<ContextBudgetMode>(
                value: ContextBudgetMode.auto,
                child: Text(strings['settings.contextModeAuto']),
              ),
              DropdownMenuItem<ContextBudgetMode>(
                value: ContextBudgetMode.manual,
                child: Text(strings['settings.contextModeManual']),
              ),
            ],
            onChanged: (ContextBudgetMode? value) {
              if (value == null) return;
              _commit(settings.copyWith(contextMode: value));
            },
          ),
        ),
        if (settings.contextMode == ContextBudgetMode.manual)
          _LabeledSlider(
            label: strings['settings.contextBudget'],
            valueLabel: '${settings.maxContextTokens} tokens',
            value: settings.maxContextTokens.toDouble().clamp(2000, 128000),
            min: 2000,
            max: 128000,
            divisions: 63,
            onChanged: (double value) => _preview(
              settings.copyWith(maxContextTokens: (value / 2000).round() * 2000),
            ),
            onChangeEnd: (_) => _commit(_settings),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              strings.t('settings.trueEffectiveWindow', <String, Object?>{
                'window': '$effectiveWindow',
                'story': '${settings.maxContextTokens}',
                'provider': '${effectiveProvider?.contextWindow ?? settings.maxContextTokens}',
                'input': '${math.max(0, effectiveWindow - effectiveReserved)}',
              }),
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
          ),
        ),
        if (effectiveProvider case final ProviderProfile capWindowProvider
            when settings.maxContextTokens > capWindowProvider.contextWindow)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
                onPressed: () => widget.onEditProviderWindow(capWindowProvider),
                icon: const Icon(Icons.info_outline, size: 18),
                label: Flexible(
                  child: Text(
                    strings.t('settings.providerWindowLimitHint', <String, Object?>{
                      'window': '${capWindowProvider.contextWindow}',
                    }),
                  ),
                ),
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                strings.t('outline.pacingValue', <String, Object?>{'n': settings.pacing}),
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              Text(
                strings['outline.pacingHint'],
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
              ),
            ],
          ),
        ),
        Slider(
          min: 1,
          max: 10,
          divisions: 9,
          value: settings.pacing.toDouble().clamp(1, 10),
          label: '${settings.pacing}',
          onChanged: (double value) => _preview(settings.copyWith(pacing: value.round())),
          onChangeEnd: (_) => _commit(_settings),
        ),
        ListTile(
          leading: const Icon(Icons.account_tree_outlined),
          title: Text(strings['outline.title']),
          subtitle: Text(strings['outline.editHint']),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => context.push<void>('/story/${widget.story.id}/outline'),
        ),
        ListTile(
          leading: const Icon(Icons.text_fields),
          title: Text(strings['reading.title']),
          subtitle: Text(strings['settings.readingHint']),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => showReadingSettingsSheet(context, storyId: widget.story.id),
        ),
        SwitchListTile(
          title: Text(strings['statusBar.enabled']),
          subtitle: Text(strings['statusBar.enabledHint']),
          value: settings.statusBarEnabled,
          onChanged: (bool value) => _commit(settings.copyWith(statusBarEnabled: value)),
        ),
        ListTile(
          leading: const Icon(Icons.dashboard_customize_outlined),
          title: Text(strings['statusBar.manage']),
          subtitle: Text(strings['statusBar.title']),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => showStatusBarSheet(context, storyId: widget.story.id),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: DropdownButtonFormField<StateWriteMode>(
            initialValue: settings.stateWriteMode,
            decoration: InputDecoration(labelText: strings['settings.stateWriteModeLabel']),
            items: <DropdownMenuItem<StateWriteMode>>[
              DropdownMenuItem<StateWriteMode>(
                value: StateWriteMode.autoCommit,
                child: Text(strings['settings.stateWriteMode.auto']),
              ),
              DropdownMenuItem<StateWriteMode>(
                value: StateWriteMode.confirm,
                child: Text(strings['settings.confirmState']),
              ),
              DropdownMenuItem<StateWriteMode>(
                value: StateWriteMode.off,
                child: Text(strings['settings.stateWriteMode.off']),
              ),
            ],
            onChanged: (StateWriteMode? value) {
              if (value != null) _commit(settings.copyWith(stateWriteMode: value));
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: DropdownButtonFormField<CharacterIntakeMode>(
            initialValue: settings.characterIntakeMode,
            decoration: InputDecoration(
              labelText: strings['settings.characterIntake'],
              helperText: strings['settings.characterIntakeHint'],
            ),
            items: <DropdownMenuItem<CharacterIntakeMode>>[
              for (final CharacterIntakeMode mode in CharacterIntakeMode.values)
                DropdownMenuItem<CharacterIntakeMode>(
                  value: mode,
                  child: Text(strings['settings.intake.${mode.name}']),
                ),
            ],
            onChanged: (CharacterIntakeMode? mode) async {
              if (mode == null) return;
              if (mode == CharacterIntakeMode.auto) {
                final bool? ok = await showDialog<bool>(
                  context: context,
                  builder: (BuildContext context) => AlertDialog(
                    content: Text(strings['settings.intakeAutoConfirm']),
                    actions: <Widget>[
                      TextButton(
                        onPressed: () => Navigator.of(context).pop(false),
                        child: Text(strings['common.cancel']),
                      ),
                      FilledButton(
                        onPressed: () => Navigator.of(context).pop(true),
                        child: Text(strings['common.confirm']),
                      ),
                    ],
                  ),
                );
                if (ok != true) return;
              }
              _commit(settings.copyWith(characterIntakeMode: mode));
            },
          ),
        ),
        SwitchListTile(
          title: Text(strings['settings.suggestions']),
          value: settings.suggestionsEnabled,
          onChanged: (bool value) => _commit(settings.copyWith(suggestionsEnabled: value)),
        ),
        if (settings.suggestionsEnabled)
          _LabeledSlider(
            label: strings['settings.suggestionCount'],
            valueLabel: '${settings.suggestionCount}',
            value: settings.suggestionCount.toDouble().clamp(1, 4),
            min: 1,
            max: 4,
            divisions: 3,
            onChanged: (double value) =>
                _preview(settings.copyWith(suggestionCount: value.round())),
            onChangeEnd: (_) => _commit(_settings),
          ),
        SwitchListTile(
          title: Text(strings['image.autoPrompt']),
          subtitle: Text(strings['image.autoPromptHint']),
          value: settings.autoImagePrompt,
          onChanged: (bool value) => _commit(settings.copyWith(autoImagePrompt: value)),
        ),
        SwitchListTile(
          title: Text(strings['settings.streaming']),
          value: settings.streamingEnabled,
          onChanged: (bool value) => _commit(settings.copyWith(streamingEnabled: value)),
        ),
        if (textProviders.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: DropdownButtonFormField<String?>(
              initialValue: selectedProvider,
              decoration: InputDecoration(labelText: strings['settings.provider']),
              items: <DropdownMenuItem<String?>>[
                DropdownMenuItem<String?>(
                    value: null, child: Text(strings['settings.autoProvider'])),
                ...textProviders.map((ProviderProfile e) => DropdownMenuItem<String?>(
                      value: e.id,
                      child: Text(
                        e.enabled ? e.name : '${e.name} · ${strings['image.disabled']}',
                      ),
                    )),
              ],
              onChanged: (String? value) => _commit(
                settings.copyWith(
                  providerId: value,
                  clearProviderId: value == null,
                ),
              ),
            ),
          ),
        if (effectiveProvider != null)
          ListTile(
            dense: true,
            leading: const Icon(Icons.memory_outlined, size: 20),
            title: Text(strings['settings.modelOverride']),
            subtitle: Text(
              settings.modelId?.trim().isNotEmpty == true
                  ? settings.modelId!
                  : strings.t('settings.modelDefault', <String, Object?>{
                      'model': effectiveProvider.defaultModel.isEmpty
                          ? '—'
                          : effectiveProvider.defaultModel,
                    }),
            ),
            trailing: settings.modelId != null
                ? IconButton(
                    tooltip: strings['settings.clearModelOverride'],
                    icon: const Icon(Icons.clear, size: 18),
                    onPressed: () => _commit(settings.copyWith(clearModelId: true)),
                  )
                : const Icon(Icons.edit_outlined, size: 18),
            onTap: () => _editModelOverride(
              title: strings['settings.modelOverride'],
              current: settings.modelId,
              strings: strings,
              hint: strings['settings.modelOverrideHint'],
              apply: (String? value) => _commit(
                settings.copyWith(modelId: value, clearModelId: value == null),
              ),
            ),
          ),
        ExpansionTile(
          tilePadding: const EdgeInsets.symmetric(horizontal: 16),
          childrenPadding: const EdgeInsets.only(bottom: 12),
          title: Text(strings['settings.advanced']),
          subtitle: Text(
            strings['settings.advancedHint'],
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
          ),
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text(
                    strings['settings.narratorVoice'],
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 6),
                  SegmentedButton<NarratorVoice>(
                    segments: <ButtonSegment<NarratorVoice>>[
                      ButtonSegment<NarratorVoice>(
                        value: NarratorVoice.secondPerson,
                        label: Text(strings['settings.narratorVoice.second']),
                      ),
                      ButtonSegment<NarratorVoice>(
                        value: NarratorVoice.thirdPerson,
                        label: Text(strings['settings.narratorVoice.third']),
                      ),
                    ],
                    selected: <NarratorVoice>{settings.narratorVoice},
                    onSelectionChanged: (Set<NarratorVoice> value) =>
                        _commit(settings.copyWith(narratorVoice: value.first)),
                  ),
                ],
              ),
            ),
            if (widget.characters.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
                child: DropdownButtonFormField<String>(
                  initialValue: widget.characters.any(
                    (Character c) => c.id == settings.narratorCharacterId,
                  )
                      ? settings.narratorCharacterId
                      : '__auto__',
                  decoration: InputDecoration(
                    labelText: strings['settings.narratorCharacter'],
                  ),
                  items: <DropdownMenuItem<String>>[
                    DropdownMenuItem<String>(
                      value: '__auto__',
                      child: Text(strings['settings.narratorAuto']),
                    ),
                    ...widget.characters.map((Character c) => DropdownMenuItem<String>(
                          value: c.id,
                          child: Text(c.name),
                        )),
                  ],
                  onChanged: (String? value) {
                    if (value == null) return;
                    final bool auto = value == '__auto__';
                    _commit(settings.copyWith(
                      narratorCharacterId: auto ? null : value,
                      clearNarratorCharacter: auto,
                    ));
                  },
                ),
              ),
            _LabeledSlider(
              label: strings['settings.groupMaxSpeakers'],
              valueLabel: '${settings.groupMaxSpeakers}',
              value: settings.groupMaxSpeakers.toDouble().clamp(1, 4),
              min: 1,
              max: 4,
              divisions: 3,
              onChanged: (double value) => _preview(
                settings.copyWith(groupMaxSpeakers: value.round()),
              ),
              onChangeEnd: (_) => _commit(_settings),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  strings['settings.groupMaxSpeakersHint'],
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Chip(label: Text(presetLabelKey)),
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(minimumSize: const Size(44, 44)),
                    onPressed: widget.activePreset == null
                        ? null
                        : () => widget.onApplyPresetSampling(widget.activePreset!),
                    icon: const Icon(Icons.restore, size: 16),
                    label: Text(strings['sampling.restoreFromPreset']),
                  ),
                ],
              ),
            ),
            _LabeledSlider(
              label: strings['settings.temperature'],
              valueLabel: plan.temperature.toStringAsFixed(2),
              value: settings.temperature.clamp(0.0, maxTemperature).toDouble(),
              min: 0.0,
              max: maxTemperature,
              divisions: (maxTemperature * 20).round().clamp(1, 100),
              onChanged: (double value) => _preview(settings.copyWith(temperature: value)),
              onChangeEnd: (_) => _commit(_settings),
            ),
            _LabeledSlider(
              label: strings['settings.topP'],
              valueLabel: plan.topP.toStringAsFixed(2),
              value: settings.topP.clamp(0.0, 1.0).toDouble(),
              min: 0.0,
              max: 1.0,
              divisions: 20,
              onChanged: (double value) => _preview(settings.copyWith(topP: value)),
              onChangeEnd: (_) => _commit(_settings),
            ),
            _LabeledSlider(
              label: strings['settings.frequencyPenalty'],
              valueLabel: settings.frequencyPenalty.toStringAsFixed(2),
              value: settings.frequencyPenalty.clamp(-2.0, 2.0).toDouble(),
              min: -2.0,
              max: 2.0,
              divisions: 40,
              onChanged: (double value) => _preview(settings.copyWith(frequencyPenalty: value)),
              onChangeEnd: (_) => _commit(_settings),
            ),
            _LabeledSlider(
              label: strings['settings.presencePenalty'],
              valueLabel: settings.presencePenalty.toStringAsFixed(2),
              value: settings.presencePenalty.clamp(-2.0, 2.0).toDouble(),
              min: -2.0,
              max: 2.0,
              divisions: 40,
              onChanged: (double value) => _preview(settings.copyWith(presencePenalty: value)),
              onChangeEnd: (_) => _commit(_settings),
            ),
            _LabeledSlider(
              label: strings['settings.minP'],
              valueLabel: settings.minP.toStringAsFixed(2),
              value: settings.minP.clamp(0.0, 1.0).toDouble(),
              min: 0.0,
              max: 1.0,
              divisions: 20,
              onChanged: (double value) => _preview(settings.copyWith(minP: value)),
              onChangeEnd: (_) => _commit(_settings),
            ),
            _LabeledSlider(
              label: strings['settings.maxOutputTokens'],
              valueLabel: '${plan.maxTokens}',
              value: settings.maxOutputTokens.toDouble().clamp(256, 8192),
              min: 256,
              max: 8192,
              divisions: 62,
              onChanged: (double value) {
                final int tokens = (value / 128).round() * 128;
                _preview(settings.copyWith(
                  maxOutputTokens: tokens,
                  reservedOutputTokens: tokens,
                ));
              },
              onChangeEnd: (_) => _commit(_settings),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  strings['settings.maxOutputTokensHint'],
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                ),
              ),
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.block, size: 20),
              title: Text(strings['settings.stopSequences']),
              subtitle: Text(
                settings.stopSequences.isEmpty
                    ? strings['settings.stopNone']
                    : settings.stopSequences
                        .map((String e) => e.replaceAll('\n', r'\n'))
                        .join('  |  '),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: settings.stopSequences.isEmpty
                  ? const Icon(Icons.add, size: 18)
                  : IconButton(
                      tooltip: strings['settings.stopClear'],
                      icon: const Icon(Icons.clear, size: 18),
                      onPressed: () => _commit(
                        settings.copyWith(stopSequences: const <String>[]),
                      ),
                    ),
              onTap: () => _editStopSequences(strings),
            ),
            if (samplingNotes.isNotEmpty)
              Container(
                margin: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    for (final String note in samplingNotes)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Icon(
                              Icons.info_outline,
                              size: 14,
                              color: Theme.of(context).colorScheme.secondary,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                note,
                                style: Theme.of(context).textTheme.labelSmall,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            _LabeledSlider(
              label: strings['settings.memoryRecall'],
              valueLabel: '${settings.memoryRecallLimit}',
              value: settings.memoryRecallLimit.toDouble().clamp(4, 30),
              min: 4,
              max: 30,
              divisions: 26,
              onChanged: (double value) =>
                  _preview(settings.copyWith(memoryRecallLimit: value.round())),
              onChangeEnd: (_) => _commit(_settings),
            ),
            _LabeledSlider(
              label: strings['settings.summarizeEvery'],
              valueLabel: '${settings.summarizeEveryTurns}',
              value: settings.summarizeEveryTurns.toDouble().clamp(2, 40),
              min: 2,
              max: 40,
              divisions: 38,
              onChanged: (double value) =>
                  _preview(settings.copyWith(summarizeEveryTurns: value.round())),
              onChangeEnd: (_) => _commit(_settings),
            ),
            _LabeledSlider(
              label: strings['settings.lorebookDepth'],
              valueLabel: '${settings.lorebookScanDepth}',
              value: settings.lorebookScanDepth.toDouble().clamp(0, 12),
              min: 0,
              max: 12,
              divisions: 12,
              onChanged: (double value) =>
                  _preview(settings.copyWith(lorebookScanDepth: value.round())),
              onChangeEnd: (_) => _commit(_settings),
            ),
            SwitchListTile(
              title: Text(strings['settings.allowStateWrites']),
              subtitle: Text(strings['settings.allowStateWritesHint']),
              value: settings.allowModelStateWrites,
              onChanged: (bool value) => _commit(settings.copyWith(allowModelStateWrites: value)),
            ),
            SwitchListTile(
              title: Text(strings['settings.regexEnabled']),
              subtitle: Text(strings['settings.regexEnabledHint']),
              value: settings.regexEnabled,
              onChanged: (bool value) => _commit(settings.copyWith(regexEnabled: value)),
            ),
            SwitchListTile(
              title: Text(strings['settings.enableCritic']),
              subtitle: Text(strings['settings.enableCriticHint']),
              value: settings.enableCritic,
              onChanged: (bool value) => _commit(settings.copyWith(enableCritic: value)),
            ),
            SwitchListTile(
              title: Text(strings['settings.enableDirector']),
              subtitle: Text(strings['settings.enableDirectorHint']),
              value: settings.enableDirector,
              onChanged: (bool value) => _commit(settings.copyWith(enableDirector: value)),
            ),
            SwitchListTile(
              title: Text(strings['settings.cacheFriendlyLayout']),
              subtitle: Text(strings['settings.cacheFriendlyLayoutHint']),
              value: settings.contextLayoutMode == ContextLayoutMode.cacheFriendly,
              onChanged: (bool value) => _commit(settings.copyWith(
                contextLayoutMode:
                    value ? ContextLayoutMode.cacheFriendly : ContextLayoutMode.defaultLayout,
              )),
            ),
            ListTile(
              dense: true,
              title: Text(strings['settings.dailyTokenBudget']),
              subtitle: Text(
                settings.dailyTokenBudget <= 0
                    ? strings['settings.dailyTokenBudgetOff']
                    : strings.t('settings.dailyTokenBudgetValue', <String, Object?>{
                        'n': settings.dailyTokenBudget,
                      }),
              ),
              trailing: const Icon(Icons.edit_outlined, size: 18),
              onTap: () => _editModelOverride(
                title: strings['settings.dailyTokenBudget'],
                current: settings.dailyTokenBudget > 0 ? '${settings.dailyTokenBudget}' : null,
                strings: strings,
                hint: strings['settings.dailyTokenBudgetHint'],
                apply: (String? value) => _commit(settings.copyWith(
                  dailyTokenBudget: int.tryParse((value ?? '').trim()) ?? 0,
                )),
              ),
            ),
            SwitchListTile(
              title: Text(strings['settings.utilityModel']),
              subtitle: Text(strings['settings.utilityModelHint']),
              value: settings.useUtilityModel,
              onChanged: (bool value) {
                if (!value) {
                  _commit(settings.copyWith(useUtilityModel: false));
                  return;
                }
                final bool valid =
                    utilityProviders.any((ProviderProfile p) => p.id == settings.utilityProviderId);
                final String? fallback =
                    utilityProviders.isEmpty ? null : utilityProviders.first.id;
                _commit(settings.copyWith(
                  useUtilityModel: true,
                  utilityProviderId: valid ? settings.utilityProviderId : fallback,
                ));
              },
            ),
            if (settings.useUtilityModel)
              if (utilityProviders.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Text(
                    strings['settings.utilityNoProvider'],
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: Theme.of(context).colorScheme.error,
                        ),
                  ),
                )
              else ...<Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: DropdownButtonFormField<String>(
                    initialValue: utilityProviders.any(
                      (ProviderProfile p) => p.id == settings.utilityProviderId,
                    )
                        ? settings.utilityProviderId
                        : utilityProviders.first.id,
                    decoration: InputDecoration(
                      labelText: strings['settings.utilityProvider'],
                    ),
                    items: utilityProviders
                        .map((ProviderProfile p) => DropdownMenuItem<String>(
                              value: p.id,
                              child: Text(
                                p.defaultModel.isEmpty ? p.name : '${p.name} · ${p.defaultModel}',
                                overflow: TextOverflow.ellipsis,
                              ),
                            ))
                        .toList(growable: false),
                    onChanged: (String? value) {
                      if (value == null) return;
                      _commit(settings.copyWith(utilityProviderId: value));
                    },
                  ),
                ),
                ListTile(
                  dense: true,
                  title: Text(strings['settings.utilityModelOverride']),
                  subtitle: Text(
                    settings.utilityModelId?.trim().isNotEmpty == true
                        ? settings.utilityModelId!
                        : strings.t('settings.modelDefault', <String, Object?>{
                            'model': selectedUtility != null &&
                                    selectedUtility.defaultModel.trim().isNotEmpty
                                ? selectedUtility.defaultModel
                                : '—',
                          }),
                  ),
                  trailing: settings.utilityModelId != null
                      ? IconButton(
                          tooltip: strings['settings.clearModelOverride'],
                          icon: const Icon(Icons.clear, size: 18),
                          onPressed: () => _commit(settings.copyWith(clearUtilityModelId: true)),
                        )
                      : const Icon(Icons.edit_outlined, size: 18),
                  onTap: () => _editModelOverride(
                    title: strings['settings.utilityModelOverride'],
                    current: settings.utilityModelId,
                    strings: strings,
                    hint: strings['settings.modelOverrideHint'],
                    apply: (String? value) => _commit(
                      settings.copyWith(
                        utilityModelId: value,
                        clearUtilityModelId: value == null,
                      ),
                    ),
                  ),
                ),
              ],
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: DropdownButtonFormField<String?>(
                initialValue:
                    textProviders.any((ProviderProfile p) => p.id == settings.fallbackProviderId)
                        ? settings.fallbackProviderId
                        : null,
                decoration: InputDecoration(
                  labelText: strings['settings.fallbackProvider'],
                  helperText: strings['settings.fallbackProviderHint'],
                ),
                items: <DropdownMenuItem<String?>>[
                  DropdownMenuItem<String?>(
                    value: null,
                    child: Text(strings['settings.fallbackNone']),
                  ),
                  ...textProviders.map((ProviderProfile p) => DropdownMenuItem<String?>(
                        value: p.id,
                        child: Text(
                          p.defaultModel.isEmpty ? p.name : '${p.name} · ${p.defaultModel}',
                          overflow: TextOverflow.ellipsis,
                        ),
                      )),
                ],
                onChanged: (String? value) => _commit(settings.copyWith(
                  fallbackProviderId: value,
                  clearFallbackProvider: value == null,
                  clearFallbackModel: value == null,
                )),
              ),
            ),
            if (settings.fallbackProviderId != null)
              ListTile(
                dense: true,
                title: Text(strings['settings.fallbackModelOverride']),
                subtitle: Text(
                  settings.fallbackModelId?.trim().isNotEmpty == true
                      ? settings.fallbackModelId!
                      : strings.t('settings.modelDefault', <String, Object?>{
                          'model': textProviders
                                  .where((ProviderProfile p) => p.id == settings.fallbackProviderId)
                                  .map((ProviderProfile p) => p.defaultModel)
                                  .firstOrNull ??
                              '—',
                        }),
                ),
                trailing: settings.fallbackModelId != null
                    ? IconButton(
                        tooltip: strings['settings.clearModelOverride'],
                        icon: const Icon(Icons.clear, size: 18),
                        onPressed: () => _commit(settings.copyWith(clearFallbackModel: true)),
                      )
                    : const Icon(Icons.edit_outlined, size: 18),
                onTap: () => _editModelOverride(
                  title: strings['settings.fallbackModelOverride'],
                  current: settings.fallbackModelId,
                  strings: strings,
                  hint: strings['settings.modelOverrideHint'],
                  apply: (String? value) => _commit(
                    settings.copyWith(
                      fallbackModelId: value,
                      clearFallbackModel: value == null,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

class _LabeledSlider extends StatelessWidget {
  const _LabeledSlider({
    required this.label,
    required this.valueLabel,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.onChanged,
    required this.onChangeEnd,
  });

  final String label;
  final String valueLabel;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onChangeEnd;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(label, style: Theme.of(context).textTheme.bodyMedium),
              ),
              Text(valueLabel, style: Theme.of(context).textTheme.labelMedium),
            ],
          ),
          Slider(
            value: value.clamp(min, max).toDouble(),
            min: min,
            max: max,
            divisions: divisions,
            onChanged: onChanged,
            onChangeEnd: onChangeEnd,
          ),
        ],
      ),
    );
  }
}

class _BackupSection extends ConsumerStatefulWidget {
  const _BackupSection({required this.strings});

  final AppStrings strings;

  @override
  ConsumerState<_BackupSection> createState() => _BackupSectionState();
}

class _BackupSectionState extends ConsumerState<_BackupSection> {
  final TextEditingController _password = TextEditingController();
  final TextEditingController _filter = TextEditingController();
  bool _includeImages = false;
  String _query = '';

  @override
  void dispose() {
    _password.dispose();
    _filter.dispose();
    super.dispose();
  }

  Future<void> _run(String? storyId) async {
    final AppStrings s = widget.strings;
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    try {
      final Directory dir = await getApplicationDocumentsDirectory();
      final String path = await ref.read(backupServiceProvider).writeEncryptedBackup(
            directory: dir.path,
            storyId: storyId,
            password: _password.text,
            includeImages: _includeImages,
          );
      messenger.showSnackBar(
        SnackBar(
          content: Text(s.t('settings.backupDone', <String, Object?>{'path': p.basename(path)})),
        ),
      );
      await Share.shareXFiles(<XFile>[XFile(path)], subject: p.basename(path));
    } on AppException catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = widget.strings;
    final List<Story> all =
        ref.read(runtimeProvider).stories.recent(limit: 2000, includeArchived: true);
    final List<Story> stories = _query.trim().isEmpty
        ? all
        : all
            .where((Story e) => e.title.toLowerCase().contains(_query.trim().toLowerCase()))
            .toList(growable: false);
    final Map<String, int> counts =
        ref.read(runtimeProvider).stories.messageCounts(stories.map((Story e) => e.id));
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: TextField(
            controller: _password,
            obscureText: true,
            decoration: InputDecoration(
              labelText: s['settings.backupPassword'],
              helperText: s['settings.backupHint'],
            ),
          ),
        ),
        SwitchListTile(
          dense: true,
          title: Text(s['settings.backupIncludeImages']),
          subtitle: Text(s['settings.backupIncludeImagesHint']),
          value: _includeImages,
          onChanged: (bool value) => setState(() => _includeImages = value),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
          child: Row(
            children: <Widget>[
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => _run(null),
                  icon: const Icon(Icons.library_books_outlined, size: 18),
                  label: Text(s['settings.backupLibrary']),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
          child: TextField(
            controller: _filter,
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search, size: 18),
              hintText: s['settings.backupSearch'],
            ),
            onChanged: (String value) => setState(() => _query = value),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(
            children: <Widget>[
              for (final Story story in stories)
                ListTile(
                  dense: true,
                  title: Text(story.title),
                  subtitle: Text(
                    '${story.status == EntityStatus.archived ? s['home.archivedBadge'] : ''}'
                    '${story.status == EntityStatus.archived ? ' · ' : ''}'
                    '${s.t('home.messages', <String, Object?>{'n': counts[story.id] ?? 0})}',
                  ),
                  trailing: IconButton(
                    tooltip: s['settings.backup'],
                    icon: const Icon(Icons.lock_outline, size: 20),
                    onPressed: () => _run(story.id),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 22, 16, 8),
      child: Text(
        title,
        style: Theme.of(context).textTheme.titleSmall?.copyWith(
              color: Theme.of(context).colorScheme.primary,
              letterSpacing: 0.4,
            ),
      ),
    );
  }
}

/// A parsed ComfyUI API workflow: node count plus the titles the adapter needs.
class _WorkflowInfo {
  const _WorkflowInfo({
    required this.raw,
    required this.nodeCount,
    required this.titles,
  });

  final String raw;
  final int nodeCount;
  final List<String> titles;
}

/// Validates a ComfyUI *API* workflow: a dict of nodes, one titled prompt and
/// one titled negative, both CLIPTextEncode. Anything else is rejected before
/// it reaches the adapter (which would answer with a bare HTTP 400).
_WorkflowInfo? _workflowInfo(String raw) {
  if (raw.trim().isEmpty) return null;
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    return null;
  }
  if (decoded is! Map) return null;
  int nodes = 0;
  bool prompt = false;
  bool negative = false;
  final List<String> titles = <String>[];
  for (final Object? value in decoded.values) {
    if (value is! Map) continue;
    if (value['class_type'] is! String) continue;
    nodes++;
    final Object? meta = value['_meta'];
    final Object? title = meta is Map ? meta['title'] : null;
    if (title is String) {
      titles.add(title);
      if (title == 'prompt') prompt = true;
      if (title == 'negative') negative = true;
    }
  }
  if (nodes == 0 || !prompt || !negative) return null;
  return _WorkflowInfo(raw: raw, nodeCount: nodes, titles: titles);
}

ComfyConfig _withWorkflow(ComfyConfig base, String raw) => ComfyConfig(
      serverUrl: base.serverUrl,
      workflowJson: raw,
      positiveNode: base.positiveNode,
      negativeNode: base.negativeNode,
      steps: base.steps,
      cfg: base.cfg,
      width: base.width,
      height: base.height,
      samplerName: base.samplerName,
    );

Future<_WorkflowInfo?> _importWorkflowFile() async {
  final FilePickerResult? result = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: <String>['json'],
    withData: true,
  );
  if (result == null || result.files.isEmpty) return null;
  final PlatformFile file = result.files.first;
  try {
    final String raw = file.bytes != null
        ? utf8.decode(file.bytes!, allowMalformed: true)
        : await File(file.path ?? '').readAsString();
    return _workflowInfo(raw);
  } on Object {
    return null;
  }
}

Future<_WorkflowInfo?> _bundledWorkflow() async {
  try {
    final String raw = await rootBundle.loadString('assets/comfy/anima_workflow.json');
    return _workflowInfo(raw);
  } on Object {
    return null;
  }
}
