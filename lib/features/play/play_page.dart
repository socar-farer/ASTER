import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/providers.dart';
import '../../core/context/context_compiler.dart';
import '../../core/context/state_view.dart'
    show formatStateValue, kStateGroupLabels, stateGroupKeyOf;
import '../../core/domain/cast_proposal.dart';
import '../../core/domain/message.dart';
import '../../core/domain/narrative_segments.dart';
import '../../core/domain/sampling.dart';
import '../../core/domain/state_patch.dart';
import '../../core/domain/story.dart';
import '../../core/domain/story_state.dart';
import '../../core/domain/turn.dart';
import '../../core/domain/world.dart';
import '../../core/failures.dart';
import '../../core/logger.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/backup_service.dart';
import '../../core/services/story_session.dart';
import '../../l10n/strings.dart';
import '../art/art.dart';
import '../art/avatar_sheet.dart';
import '../experts/experts_home_page.dart';
import '../home/character_card_page.dart';
import '../import/import_wizard_page.dart';
import '../import/preset_editor_page.dart';
import '../import/world_info_import.dart';
import '../style/style_editor_page.dart';
import 'background_sheet.dart';
import 'branches_sheet.dart';
import 'hidden_messages_sheet.dart';
import 'image_gen_sheet.dart';
import 'lore_editor.dart';
import 'memory_browser_sheet.dart';
import 'outline_sheet.dart';
import 'play_controller.dart';
import 'prompt_structure_sheet.dart';
import 'reading_settings_sheet.dart';
import 'search_sheet.dart';
import 'state_browser_sheet.dart';
import 'status_bar.dart';
import 'turn_diagnostics_sheet.dart';
import 'widgets/avg_reader.dart';
import 'widgets/presence_bar.dart';
import 'widgets/quick_symbols_bar.dart';
import 'widgets/segment_editor_sheet.dart';
import 'widgets/swipe_bar.dart';

class PlayPage extends ConsumerStatefulWidget {
  const PlayPage({super.key, required this.storyId, this.initialSeq});

  final String storyId;

  /// When set, the page opens a window around this message (world search hit)
  /// instead of the live tail.
  final int? initialSeq;

  @override
  ConsumerState<PlayPage> createState() => _PlayPageState();
}

class _PlayPageState extends ConsumerState<PlayPage> {
  final ScrollController _scroll = ScrollController();
  final TextEditingController _input = TextEditingController();
  final TextEditingController _director = TextEditingController();
  final FocusNode _focus = FocusNode();
  late final AppRuntime _runtime;
  Timer? _draftTimer;
  bool _directorOpen = false;
  int _lastCount = 0;
  int _lastStreamingLength = 0;

  @override
  void initState() {
    super.initState();
    _runtime = ref.read(runtimeProvider);
    _input.addListener(_onDraftChanged);
    _director.addListener(_onDraftChanged);
    // Prime the asset index so a background/portrait that points at bundled art
    // resolves truthfully instead of optimistically.
    unawaited(ArtAssets.prime().then((_) {
      if (mounted) setState(() {});
    }));
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final PlayController controller = ref.read(playControllerProvider(widget.storyId).notifier);
      await controller.init();
      if (!mounted) return;
      final String draft = controller.draftText();
      final String directorDraft = controller.directorDraftText();
      if (_input.text.isEmpty && draft.isNotEmpty) {
        _input.value = TextEditingValue(
          text: draft,
          selection: TextSelection.collapsed(offset: draft.length),
        );
      }
      if (_director.text.isEmpty && directorDraft.isNotEmpty) {
        _director.text = directorDraft;
        if (!_directorOpen) setState(() => _directorOpen = true);
      }
      final int? seq = widget.initialSeq;
      if (seq != null) {
        await controller.jumpToSeq(seq);
      }
    });
  }

  void _onDraftChanged() {
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(milliseconds: 350), _saveDraftNow);
  }

  void _saveDraftNow() {
    _draftTimer?.cancel();
    _draftTimer = null;
    final String text = _input.text;
    if (text.trim().isEmpty) {
      _runtime.settings.remove(storyDraftKey(widget.storyId));
    } else {
      _runtime.settings.set(storyDraftKey(widget.storyId), text);
    }
    final String director = _director.text;
    if (director.trim().isEmpty) {
      _runtime.settings.remove(storyDirectorDraftKey(widget.storyId));
    } else {
      _runtime.settings.set(storyDirectorDraftKey(widget.storyId), director);
    }
  }

  @override
  void dispose() {
    _saveDraftNow();
    _input.removeListener(_onDraftChanged);
    _director.removeListener(_onDraftChanged);
    _scroll.dispose();
    _input.dispose();
    _director.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _maybeAutoScroll(PlayState state) {
    final bool grew =
        state.messages.length != _lastCount || state.streaming.length != _lastStreamingLength;
    _lastCount = state.messages.length;
    _lastStreamingLength = state.streaming.length;
    if (!grew || !_scroll.hasClients) return;
    final double distance = _scroll.position.maxScrollExtent - _scroll.offset;
    if (distance > 220) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      if (state.streaming.isNotEmpty) {
        // During streaming, animateTo restarts on every flush and never
        // catches up; jump straight to the bottom instead.
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
        return;
      }
      _scroll.animateTo(
        _scroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    });
  }

  /// Failures where re-running the same player line is the right retry.
  static bool _isTurnRetryable(FailureKind kind) =>
      kind == FailureKind.network ||
      kind == FailureKind.timeout ||
      kind == FailureKind.rateLimited ||
      kind == FailureKind.server ||
      kind == FailureKind.invalidOutput;

  /// Going to settings is the fix for a missing provider, so re-run init on
  /// the way back to clear the banner without leaving the story.
  Future<void> _openSettingsAndRefresh(PlayController controller) async {
    await context.push<void>('/settings?story=${widget.storyId}');
    if (!mounted) return;
    await controller.init();
  }

  Future<void> _send([String? preset]) async {
    final PlayController controller = ref.read(playControllerProvider(widget.storyId).notifier);
    final String text = (preset ?? _input.text).trim();
    // An empty line is a real action: it asks the story to advance on its own.
    final String note = _director.text.trim();
    final bool accepted = await controller.send(text, directorNote: note.isEmpty ? null : note);
    if (!mounted) return;
    if (!accepted) {
      // A rejected send keeps the draft; say why instead of failing silently.
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(ref.read(stringsProvider)['play.busyHint'])),
      );
      return;
    }
    // Only clear what was actually submitted; a rejected send keeps the draft.
    if (preset == null && text.isNotEmpty) _input.clear();
    if (note.isNotEmpty) _director.clear();
    _saveDraftNow();
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final PlayState state = ref.watch(playControllerProvider(widget.storyId));
    final PlayController controller = ref.read(playControllerProvider(widget.storyId).notifier);
    ref.listen<int>(
      playControllerProvider(widget.storyId).select((PlayState s) => s.draftVersion),
      (int? previous, int next) {
        if (previous == next || !mounted) return;
        final String draft = controller.draftText();
        if (draft.isNotEmpty && _input.text != draft) {
          _input.value = TextEditingValue(
            text: draft,
            selection: TextSelection.collapsed(offset: draft.length),
          );
        }
      },
    );
    _maybeAutoScroll(state);

    final StorySession? session = state.session;
    final Story? story = session?.story;
    final AppRuntime runtime = ref.read(runtimeProvider);
    // Settings live in the database, so a revision bump is what re-reads them.
    ref.watch(dataRevisionProvider);
    final bool headerArt = runtime.settings.getBool('ui.playHeaderArt', fallback: true);
    final String? coverPath =
        story == null ? null : story.coverPath ?? runtime.worlds.byId(story.worldId)?.coverPath;
    final Map<String, Character> cast = story == null
        ? const <String, Character>{}
        : <String, Character>{
            for (final Character c in runtime.worlds.characters(story.worldId)) c.id: c,
          };
    // Read the settings row rather than `session.story`: the background sheet
    // writes through the DAO, so only a fresh read sees the new value.
    final StorySettings? settings = (runtime.stories.byId(widget.storyId) ?? story)?.settings;
    final double backgroundOpacity =
        (settings?.chatBackgroundOpacity ?? 0.18).clamp(0.0, 1.0).toDouble();
    final bool avgMode = settings?.scrollAvg ?? true;
    final StorySettings readingSettings =
        settings ?? session?.story.settings ?? StorySettings.defaults;
    final ThemeData outerTheme = Theme.of(context);
    final ReadingPalette? palette =
        ReadingPalette.forTheme(readingSettings.readingTheme, outerTheme.colorScheme);
    // The swipe strip only belongs under the newest reply.
    int lastReplyIndex = -1;
    for (int i = state.messages.length - 1; i >= 0; i--) {
      final Message m = state.messages[i];
      if (m.role != MessageRole.user && m.kind != MessageKind.systemNote) {
        lastReplyIndex = i;
        break;
      }
    }

    // Opening card only replaces an actually empty transcript, never a loaded
    // or generating one.
    final bool showOpening =
        session != null && state.messages.isEmpty && !state.busy && state.streaming.isEmpty;
    final bool showStreamItem =
        state.streaming.isNotEmpty || state.streamingReasoning.isNotEmpty || state.stage != null;
    final String openingSynopsis = session == null
        ? ''
        : (session.story.synopsis.trim().isNotEmpty
            ? session.story.synopsis.trim()
            : (runtime.worlds.byId(session.story.worldId)?.premise.trim() ?? ''));
    final List<_SceneFact> sceneFacts = <_SceneFact>[
      if (session != null) ...<_SceneFact>[
        if (session.state.readString('scene.location')?.trim().isNotEmpty ?? false)
          _SceneFact(
            icon: Icons.place_outlined,
            label: session.state.readString('scene.location')!.trim(),
          ),
        if (session.state.readString('scene.time')?.trim().isNotEmpty ?? false)
          _SceneFact(
            icon: Icons.schedule,
            label: session.state.readString('scene.time')!.trim(),
          ),
        if (session.state.readString('scene.weather')?.trim().isNotEmpty ?? false)
          _SceneFact(
            icon: Icons.cloud_outlined,
            label: session.state.readString('scene.weather')!.trim(),
          ),
      ],
    ];
    final List<Character> openingCast = story == null
        ? const <Character>[]
        // Read from the DAO so a portrait changed in the avatar sheet shows up
        // on the opening card without reloading the session.
        : runtime.worlds
            .characters(story.worldId)
            .where((Character c) => !c.isNarrator)
            .toList(growable: false);
    // Card imports can carry a first message plus alternates; cap at 8 so the
    // opening card never turns into a wall of text.
    final List<String> openingGreetings = (settings?.greetings ?? const <String>[])
        .map((String g) => g.trim())
        .where((String g) => g.isNotEmpty)
        .take(8)
        .toList(growable: false);

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(story?.title ?? '…'),
            if (session != null)
              InkWell(
                onTap: () => unawaited(
                  showBranchesSheet(context, storyId: widget.storyId),
                ),
                borderRadius: BorderRadius.circular(6),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Flexible(
                        child: Text(
                          '${session.branch.name} · v${session.headVersion}'
                          '${state.groupMode ? ' · ${s['play.groupBadge']}' : ''}',
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.labelSmall?.copyWith(
                                color: Theme.of(context).colorScheme.onSurfaceVariant,
                              ),
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(
                        Icons.arrow_drop_down,
                        size: 16,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
        actions: <Widget>[
          IconButton(
            tooltip: s['outline.title'],
            icon: const Icon(Icons.account_tree_outlined),
            onPressed: () => unawaited(showOutlineSheet(context, storyId: widget.storyId)),
          ),
          IconButton(
            tooltip: s['search.title'],
            icon: const Icon(Icons.search),
            onPressed: () => unawaited(openMessageSearch(context, storyId: widget.storyId)),
          ),
          IconButton(
            tooltip: s['play.groupMode'],
            isSelected: state.groupMode,
            icon: Icon(state.groupMode ? Icons.groups : Icons.groups_outlined),
            onPressed: controller.toggleGroupMode,
          ),
          PopupMenuButton<String>(
            onSelected: (String value) => _onMenu(value, state, controller),
            itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
              // Reading
              PopupMenuItem<String>(
                value: 'promptStructure',
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    const Icon(Icons.view_list_outlined, size: 18),
                    const SizedBox(width: 8),
                    Text(s['promptPanel.title']),
                  ],
                ),
              ),
              PopupMenuItem<String>(value: 'preview', child: Text(s['play.preview'])),
              PopupMenuItem<String>(value: 'reading', child: Text(s['reading.title'])),
              PopupMenuItem<String>(
                value: 'mode',
                child: Text(s[avgMode ? 'play.avg.bubble' : 'play.avg.scroll']),
              ),
              PopupMenuItem<String>(value: 'branches', child: Text(s['branch.title'])),
              PopupMenuItem<String>(value: 'state', child: Text(s['play.state'])),
              PopupMenuItem<String>(value: 'statusbar', child: Text(s['play.statusBar'])),
              PopupMenuItem<String>(value: 'diagnostics', child: Text(s['play.diagnostics'])),
              PopupMenuItem<String>(value: 'memory', child: Text(s['play.memory'])),
              PopupMenuItem<String>(value: 'lore', child: Text(s['play.lore'])),
              PopupMenuItem<String>(value: 'outline', child: Text(s['outline.title'])),
              const PopupMenuDivider(),
              // Look
              PopupMenuItem<String>(value: 'background', child: Text(s['play.background'])),
              PopupMenuItem<String>(value: 'cast', child: Text(s['play.cast'])),
              PopupMenuItem<String>(value: 'image', child: Text(s['play.image'])),
              const PopupMenuDivider(),
              // Tools
              PopupMenuItem<String>(value: 'style', child: Text(s['play.style'])),
              PopupMenuItem<String>(value: 'experts', child: Text(s['play.experts'])),
              PopupMenuItem<String>(value: 'presets', child: Text(s['play.presets'])),
              PopupMenuItem<String>(value: 'importCard', child: Text(s['play.importCard'])),
              PopupMenuItem<String>(value: 'importWorld', child: Text(s['play.importWorldInfo'])),
              PopupMenuItem<String>(value: 'exportWorld', child: Text(s['play.exportWorldInfo'])),
              const PopupMenuDivider(),
              // Transcript
              PopupMenuItem<String>(value: 'undo', child: Text(s['play.undo'])),
              PopupMenuItem<String>(value: 'hidden', child: Text(s['play.hiddenTitle'])),
              PopupMenuItem<String>(value: 'fork', child: Text(s['play.fork'])),
              PopupMenuItem<String>(value: 'export', child: Text(s['play.export'])),
              PopupMenuItem<String>(value: 'settings', child: Text(s['nav.settings'])),
            ],
          ),
        ],
      ),
      body: Theme(
        data: palette == null ? outerTheme : outerTheme.copyWith(colorScheme: palette.scheme),
        child: ColoredBox(
          color: palette?.background ?? Colors.transparent,
          child: Column(
            children: <Widget>[
              if (state.error != null)
                _ErrorBanner(
                  // Responses can echo prose and headers; never print them raw.
                  title: s['errorTitle.${state.error!.kind.name}'],
                  message: redact(state.error!.message),
                  retryLabel: s['common.retry'],
                  // Transient transport failures re-run the failed turn without
                  // duplicating the player's line; anything else needs a reload.
                  onRetry: state.error!.kind == FailureKind.budgetExceeded
                      ? () => unawaited(context.push<void>('/settings?story=${widget.storyId}'))
                      : () => unawaited(
                            _isTurnRetryable(state.error!.kind) ||
                                    (state.canRetryGeneration &&
                                        (state.messages.lastOrNull?.role == MessageRole.user ||
                                            state.resumableBeatId != null))
                                ? controller.retry()
                                : controller.init(),
                          ),
                  retryLabelOverride: state.error!.kind == FailureKind.budgetExceeded
                      ? s['promptPanel.openBudgetSettings']
                      : null,
                  onDismiss: () =>
                      ref.read(playControllerProvider(widget.storyId).notifier).dismissError(),
                ),
              if (state.needsSetup)
                _SetupBanner(
                  strings: s,
                  onOpenSettings: () => unawaited(_openSettingsAndRefresh(controller)),
                ),
              if (headerArt) _PlayHeaderArt(storyId: story?.id, coverPath: coverPath),
              if (session != null)
                Row(
                  children: <Widget>[
                    Expanded(
                      child: PresenceBar(
                        cast: openingCast,
                        awayCharacterIds: state.awayCharacterIds,
                        pinned: state.nextSpeaker,
                        strings: s,
                        onToggle: (Character c) => controller.togglePresence(c.id),
                        onPin: controller.pinNextSpeaker,
                      ),
                    ),
                    IconButton(
                      tooltip: s[avgMode ? 'play.avg.bubble' : 'play.avg.scroll'],
                      icon: Icon(avgMode ? Icons.menu_book_outlined : Icons.chat_bubble_outline),
                      onPressed: () => unawaited(controller.setScrollAvg(!avgMode)),
                    ),
                    IconButton(
                      tooltip: s['reading.title'],
                      icon: const Icon(Icons.text_fields),
                      onPressed: () => unawaited(
                        showReadingSettingsSheet(context, storyId: widget.storyId),
                      ),
                    ),
                  ],
                ),
              if (session != null && (settings?.statusBarEnabled ?? true))
                StatusBarView(
                  storyId: widget.storyId,
                  state: session.state,
                  strings: s,
                  onEditValue: controller.setUserStateValue,
                  onManage: () => unawaited(showStatusBarSheet(
                    context,
                    storyId: widget.storyId,
                    onEditValue: controller.setUserStateValue,
                  )),
                  speakerId: state.streamingSpeaker?.id ??
                      state.messages.reversed
                          .where((Message m) =>
                              m.role == MessageRole.character && m.characterId != null)
                          .map((Message m) => m.characterId)
                          .firstOrNull,
                ),
              if (state.anchorSeq != null)
                Container(
                  color: Theme.of(context).colorScheme.secondaryContainer,
                  padding: const EdgeInsets.fromLTRB(12, 2, 4, 2),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          s.t('search.viewing', <String, Object?>{'seq': state.anchorSeq}),
                          style: Theme.of(context).textTheme.labelSmall,
                        ),
                      ),
                      TextButton(
                        onPressed: controller.returnToLatest,
                        child: Text(s['search.backToLatest']),
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: _ChatBackdrop(
                  path: settings?.chatBackgroundPath,
                  opacity: backgroundOpacity,
                  seed: widget.storyId,
                  child: ListView.builder(
                    controller: _scroll,
                    padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
                    itemCount: state.messages.length + 1 + (showStreamItem ? 1 : 0),
                    itemBuilder: (BuildContext context, int index) {
                      if (index == 0) {
                        return Column(
                          children: <Widget>[
                            if (state.hasOlder)
                              TextButton(
                                onPressed: controller.loadOlder,
                                child: Text(s['play.loadOlder']),
                              ),
                            if (state.info != null)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: Text(
                                  state.info!,
                                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                                        color: Theme.of(context).colorScheme.primary,
                                      ),
                                ),
                              ),
                            // A fresh story has no transcript yet; without this the
                            // first screen is just blank space.
                            if (showOpening)
                              _OpeningCard(
                                strings: s,
                                synopsis: openingSynopsis,
                                scene: sceneFacts,
                                cast: openingCast,
                                needsSetup: state.needsSetup,
                                greetings: openingGreetings,
                                onPickGreeting: (String text) =>
                                    unawaited(controller.startWithGreeting(text)),
                              ),
                          ],
                        );
                      }
                      if (index == state.messages.length + 1) {
                        return _StreamingBubble(
                          text: state.streaming,
                          reasoning: state.streamingReasoning,
                          strings: s,
                          speaker: state.streamingSpeaker?.name,
                          stageLabel: state.stage == null ? null : _stageLabel(s, state.stage!),
                        );
                      }
                      final Message message = state.messages[index - 1];
                      final int listIndex = index - 1;
                      final Character? speaker =
                          message.characterId == null ? null : cast[message.characterId];
                      final bool systemNote = message.kind == MessageKind.systemNote ||
                          message.role == MessageRole.system;
                      final bool useAvg = avgMode &&
                          !systemNote &&
                          message.role != MessageRole.user &&
                          message.kind != MessageKind.image;
                      // Only the newest reply can carry a swipe strip; querying every
                      // row on every streaming frame would hammer SQLite.
                      final int swipeCount = listIndex != lastReplyIndex ||
                              session == null ||
                              message.role == MessageRole.user
                          ? 0
                          : session.swipesOf(message.id).length;
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          if (useAvg)
                            AvgMessageView(
                              message: message,
                              cast: cast,
                              settings: readingSettings,
                              strings: s,
                              displayTransform: (String text) {
                                final int depth =
                                    (state.messages.length - 1 - listIndex).clamp(0, 10000);
                                final String withRegex = session?.applyDisplayRegex(
                                      text,
                                      depth: depth,
                                    ) ??
                                    text;
                                return ref.read(runtimeProvider).pluginManager.displayText(
                                      withRegex,
                                      storyId: widget.storyId,
                                      worldId: state.session?.story.worldId,
                                    );
                              },
                              onLongPressAt: (int? segment) => unawaited(
                                _showMessageMenu(
                                  message,
                                  controller,
                                  s,
                                  segmentIndex: segment,
                                ),
                              ),
                            )
                          else
                            _MessageBubble(
                              message: message,
                              displayContent: systemNote
                                  ? message.content
                                  : session?.applyDisplayRegex(
                                        message.content,
                                        depth:
                                            (state.messages.length - 1 - listIndex).clamp(0, 10000),
                                      ) ??
                                      message.content,
                              character: speaker,
                              strings: s,
                              onLongPress: () => _showMessageMenu(message, controller, s),
                              onAvatarLongPress: speaker == null || story == null
                                  ? null
                                  : () => unawaited(
                                        openAvatarSheet(
                                          context,
                                          worldId: story.worldId,
                                          character: speaker,
                                        ),
                                      ),
                            ),
                          if (listIndex == lastReplyIndex && swipeCount >= 1)
                            SwipeBar(
                              index: message.activeSwipeIndex.clamp(0, swipeCount - 1).toInt(),
                              count: swipeCount,
                              strings: s,
                              onPrevious: () => unawaited(_swipe(message, -1)),
                              onNext: () => unawaited(_swipe(message, 1)),
                              regenerating: state.busy,
                              onRegenerate: () => unawaited(_regenerate(message, controller)),
                            ),
                        ],
                      );
                    },
                  ),
                ),
              ),
              if (state.canRetryGeneration && state.error == null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 2, 16, 4),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(minimumSize: const Size(44, 44)),
                      onPressed: () => unawaited(controller.retry()),
                      icon: const Icon(Icons.refresh, size: 18),
                      label: Text(s['play.retryGeneration']),
                    ),
                  ),
                ),
              if (state.pending != null)
                PendingPatchCard(
                  strings: s,
                  proposal: state.pendingProposal,
                  turn: state.pending,
                  state: session?.state,
                  onApply: controller.applyPending,
                  onDiscard: controller.discardPending,
                ),
              if (state.castProposals.isNotEmpty) ...<Widget>[
                if (state.castProposals.length > 1)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 2, 12, 0),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: <Widget>[
                        TextButton(
                          style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
                          onPressed: controller.dismissAllCastProposals,
                          child: Text(s['play.castDismissAll']),
                        ),
                        const SizedBox(width: 4),
                        FilledButton.tonal(
                          style: FilledButton.styleFrom(minimumSize: const Size(44, 44)),
                          onPressed: () => unawaited(controller.acceptAllCastProposals()),
                          child: Text(s['play.castAcceptAll']),
                        ),
                      ],
                    ),
                  ),
                for (final CastProposal proposal in state.castProposals)
                  PendingCastCard(
                    key: ValueKey<String>(proposal.id),
                    strings: s,
                    proposal: proposal,
                    onAccept: (CastProposalDraft draft) => unawaited(
                      controller.acceptCastProposal(proposal.id, edits: draft),
                    ),
                    onDismiss: () => controller.dismissCastProposal(proposal.id),
                  ),
              ],
              // Suggestions come from a live turn, so on a fresh story with no
              // provider they would be buttons that cannot do anything.
              if (state.suggestions.isNotEmpty &&
                  !state.busy &&
                  !(state.messages.isEmpty && state.needsSetup))
                _SuggestionRow(
                  items: state.suggestions,
                  onPick: (String value) => _send(value),
                  // Long-press puts the suggestion in the composer for editing
                  // instead of sending it verbatim.
                  onEdit: (String value) {
                    _input.text = value;
                    _input.selection = TextSelection.collapsed(offset: _input.text.length);
                    _focus.requestFocus();
                  },
                ),
              _Composer(
                controller: _input,
                directorController: _director,
                directorOpen: _directorOpen,
                onToggleDirector: () => setState(() => _directorOpen = !_directorOpen),
                focusNode: _focus,
                busy: state.busy,
                strings: s,
                streaming: state.streaming.isNotEmpty || state.streamingReasoning.isNotEmpty,
                ready: session != null,
                canSend: session != null && !state.needsSetup,
                onSend: _send,
                onStop: controller.stop,
                onPreview: () => _showPreview(state, controller),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _onMenu(String value, PlayState state, PlayController controller) async {
    final AppStrings s = ref.read(stringsProvider);
    switch (value) {
      case 'promptStructure':
        await showPromptStructureSheet(
          context,
          storyId: widget.storyId,
          session: state.session,
          initialDraft: _input.text,
        );
      case 'preview':
        _showPreview(state, controller);
      case 'reading':
        await showReadingSettingsSheet(context, storyId: widget.storyId);
      case 'mode':
        // Read the row, not the session: the toggle writes through the DAO.
        final bool current =
            ref.read(runtimeProvider).stories.byId(widget.storyId)?.settings.scrollAvg ?? true;
        await controller.setScrollAvg(!current);
      case 'branches':
        await showBranchesSheet(context, storyId: widget.storyId);
      case 'state':
        await showStateBrowser(
          context,
          storyId: widget.storyId,
          onEditValue: controller.setUserStateValue,
        );
      case 'statusbar':
        await showStatusBarSheet(
          context,
          storyId: widget.storyId,
          onEditValue: controller.setUserStateValue,
        );
      case 'diagnostics':
        await showTurnDiagnosticsSheet(
          context,
          storyId: widget.storyId,
          turn: state.lastTurn,
        );
      case 'memory':
        await showMemoryBrowser(context, storyId: widget.storyId);
      case 'image':
        final StorySession? session = state.session;
        if (session == null) return;
        final Message? last = state.messages.isEmpty ? null : state.messages.last;
        await showImageGenerationSheet(
          context,
          storyId: widget.storyId,
          branchId: session.branch.id,
          initialPrompt: last?.content,
        );
      case 'lore':
        await showLoreEditor(context, storyId: widget.storyId);
      case 'outline':
        await showOutlineSheet(context, storyId: widget.storyId);
      case 'background':
        await openBackgroundSheet(context, storyId: widget.storyId);
      case 'style':
        await openStyleEditor(context, storyId: widget.storyId);
      case 'experts':
        await openExpertsHome(context, storyId: widget.storyId);
      case 'presets':
        await openPresetEditor(context, storyId: widget.storyId);
      case 'importCard':
        final String? cardWorld = state.session?.story.worldId;
        if (cardWorld == null) return;
        await openImportWizard(context, worldId: cardWorld);
      case 'importWorld':
        final String? worldBookWorld = state.session?.story.worldId;
        if (worldBookWorld == null) return;
        await importWorldInfo(context, worldId: worldBookWorld);
      case 'exportWorld':
        final String? exportWorld = state.session?.story.worldId;
        if (exportWorld == null) return;
        await exportWorldInfo(context, worldId: exportWorld);
      case 'cast':
        final StorySession? castSession = state.session;
        if (castSession == null) return;
        await _showCast(castSession.story.worldId, s);
      case 'undo':
        final bool? ok = await showDialog<bool>(
          context: context,
          builder: (BuildContext context) => AlertDialog(
            content: Text(s['play.undoConfirm']),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: Text(s['common.cancel']),
              ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: Text(s['common.confirm']),
              ),
            ],
          ),
        );
        if (ok == true) await controller.undo();
      case 'hidden':
        await showHiddenMessagesSheet(context, storyId: widget.storyId);
      case 'fork':
        final int? seq = state.messages.isEmpty ? null : state.messages.last.seq;
        if (seq == null) return;
        final TextEditingController name = TextEditingController(
          text: s.t('play.forkDefault', <String, Object?>{'seq': state.messages.length}),
        );
        final bool? go = await showDialog<bool>(
          context: context,
          builder: (BuildContext context) => AlertDialog(
            title: Text(s['play.fork']),
            content: TextField(
              controller: name,
              decoration: InputDecoration(labelText: s['play.forkName']),
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: Text(s['common.cancel']),
              ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: Text(s['common.confirm']),
              ),
            ],
          ),
        );
        if (go == true) {
          await controller.fork(
            seq,
            name.text.trim().isEmpty
                ? s.t('play.forkDefault', <String, Object?>{'seq': seq})
                : name.text.trim(),
          );
        }
      case 'export':
        await _export();
      case 'settings':
        if (mounted) await context.push<void>('/settings?story=${widget.storyId}');
    }
  }

  /// Lists the cast so a portrait can be swapped without opening the world editor.
  Future<void> _showCast(String worldId, AppStrings s) async {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final List<Character> cast = runtime.worlds.characters(worldId);
    if (cast.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s['avatar.noCharacters'])),
      );
      return;
    }
    final Character? picked = await showModalBottomSheet<Character>(
      context: context,
      showDragHandle: true,
      builder: (BuildContext sheet) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: <Widget>[
            for (final Character c in cast)
              ListTile(
                leading: SizedBox(
                  width: 36,
                  height: 36,
                  child: ClipOval(
                    child: ArtBox(path: c.avatarPath, seed: c.id, label: c.name),
                  ),
                ),
                title: Text(c.name),
                subtitle: c.role.isEmpty ? null : Text(c.role),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    IconButton(
                      tooltip: s['card.open'],
                      icon: const Icon(Icons.badge_outlined, size: 20),
                      onPressed: () {
                        Navigator.of(sheet).pop();
                        Navigator.of(context).push<void>(
                          MaterialPageRoute<void>(
                            builder: (BuildContext context) => CharacterCardPage(
                              worldId: worldId,
                              characterId: c.id,
                              storyId: widget.storyId,
                            ),
                          ),
                        );
                      },
                    ),
                    TextButton(
                      onPressed: () => Navigator.of(sheet).pop(c),
                      child: Text(s['avatar.change']),
                    ),
                  ],
                ),
                onTap: () => Navigator.of(sheet).pop(c),
              ),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    await openAvatarSheet(context, worldId: worldId, character: picked);
  }

  Future<void> _export() async {
    final AppStrings s = ref.read(stringsProvider);
    final BackupService service = ref.read(backupServiceProvider);
    try {
      final Directory dir = await getApplicationDocumentsDirectory();
      final String path = await service.writeExport(
        directory: dir.path,
        storyId: widget.storyId,
        format: ExportFormat.markdown,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('play.exported', <String, Object?>{'path': p.basename(path)}))),
      );
      await Share.shareXFiles(<XFile>[XFile(path)], subject: p.basename(path));
    } on AppException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  void _showPreview(PlayState state, PlayController controller) {
    final CompiledPrompt? prompt = controller.preview(_input.text);
    final SamplingPlan? sampling = controller.samplingPlan();
    final AppStrings s = ref.read(stringsProvider);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (BuildContext context) =>
          _PreviewSheet(prompt: prompt, strings: s, sampling: sampling),
    );
  }

  /// Rewrites one narration/dialogue block of [message]. The controller keeps a
  /// revision row and re-points the active swipe, so the edit is undoable at the
  /// storage level even though the UI only shows the new text.
  Future<void> _editSegment(Message message, int index, PlayState state) async {
    final AppStrings s = ref.read(stringsProvider);
    final List<Character> cast = state.session?.cast ?? const <Character>[];
    final SegmentEditResult? result = await showSegmentEditor(
      context,
      segments: message.segments,
      index: index,
      cast: cast,
      strings: s,
    );
    if (result == null || !mounted) return;
    final List<NarrativeSegment> next = <NarrativeSegment>[...message.segments];
    if (result.delete) {
      next.removeAt(index);
    } else if (result.segment != null) {
      next[index] = result.segment!;
    }
    if (next.isEmpty) {
      // Writing an empty segment list would blank the message; keep one block.
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s['play.avg.emptySegments'])),
      );
      return;
    }
    await ref.read(playControllerProvider(widget.storyId).notifier).updateSwipeSegment(
          messageId: message.id,
          segments: next,
        );
  }

  /// Moves to another candidate version and tells the reader which world-state
  /// version their screen now reflects.
  Future<void> _swipe(Message message, int delta) async {
    final PlayController controller = ref.read(playControllerProvider(widget.storyId).notifier);
    final int? head = await controller.swipeTo(message.id, message.activeSwipeIndex + delta);
    if (!mounted || head == null) return;
    final AppStrings s = ref.read(stringsProvider);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(s.t('play.swipe.synced', <String, Object?>{'v': head}))),
    );
  }

  /// Generates one more candidate but does not switch to it: the reader keeps
  /// the version on screen and can compare with the arrows.
  Future<void> _regenerate(Message message, PlayController controller) async {
    final int? count = await controller.regenerateSwipe(message.id);
    if (!mounted || count == null) return;
    final AppStrings s = ref.read(stringsProvider);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(s.t('play.swipe.candidate', <String, Object?>{'n': count}))),
    );
  }

  Future<void> _showMessageMenu(
    Message message,
    PlayController controller,
    AppStrings s, {
    int? segmentIndex,
  }) async {
    final String? action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (BuildContext context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (segmentIndex != null)
                ListTile(
                  leading: const Icon(Icons.edit_outlined),
                  title: Text(s['play.editSegment']),
                  onTap: () => Navigator.of(context).pop('editSegment'),
                ),
              ListTile(
                leading: const Icon(Icons.edit_note),
                title: Text(segmentIndex == null ? s['play.edit'] : s['play.editWhole']),
                onTap: () => Navigator.of(context).pop('edit'),
              ),
              ListTile(
                leading: const Icon(Icons.copy),
                title: Text(s['common.copy']),
                onTap: () => Navigator.of(context).pop('copy'),
              ),
              ListTile(
                leading: const Icon(Icons.history),
                title: Text(s['play.history']),
                onTap: () => Navigator.of(context).pop('history'),
              ),
              ListTile(
                leading: const Icon(Icons.push_pin_outlined),
                title: Text(s['play.pinCanon']),
                onTap: () => Navigator.of(context).pop('pinCanon'),
              ),
              if (message.turnId != null)
                ListTile(
                  leading: const Icon(Icons.monitor_heart_outlined),
                  title: Text(s['play.diagnostics']),
                  onTap: () => Navigator.of(context).pop('diagnostics'),
                ),
              ListTile(
                leading: Icon(message.includeInPrompt
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined),
                title: Text(message.includeInPrompt
                    ? s['play.excludeFromPrompt']
                    : s['play.includeInPrompt']),
                subtitle: Text(
                  s['play.includeHint'],
                  style: Theme.of(context).textTheme.labelSmall,
                ),
                onTap: () => Navigator.of(context).pop('toggleInclude'),
              ),
              ListTile(
                leading: const Icon(Icons.call_split),
                title: Text(s['play.forkHere']),
                onTap: () => Navigator.of(context).pop('fork'),
              ),
              ListTile(
                leading: Icon(Icons.delete_outline, color: Theme.of(context).colorScheme.error),
                title: Text(
                  s['play.deleteMessage'],
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
                onTap: () => Navigator.of(context).pop('delete'),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'editSegment':
        if (segmentIndex == null) return;
        await _editSegment(
          message,
          segmentIndex,
          ref.read(playControllerProvider(widget.storyId)),
        );
      case 'edit':
        final TextEditingController text = TextEditingController(text: message.content);
        final bool? ok = await showDialog<bool>(
          context: context,
          builder: (BuildContext context) => AlertDialog(
            title: Text(s['play.edit']),
            content: TextField(controller: text, maxLines: 8),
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
        if (ok == true) await controller.editMessage(message.id, text.text);
        text.dispose();
      case 'copy':
        await Clipboard.setData(ClipboardData(text: message.content));
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(s['play.copied'])),
          );
        }
      case 'history':
        await _showMessageHistory(message, controller, s);
      case 'pinCanon':
        controller.pinMessageAsCanon(message.id);
      case 'diagnostics':
        final Turn? turn =
            message.turnId == null ? null : ref.read(runtimeProvider).turns.byId(message.turnId!);
        if (!mounted) return;
        await showTurnDiagnosticsSheet(
          context,
          storyId: widget.storyId,
          turn: turn,
        );
      case 'toggleInclude':
        final bool include = !message.includeInPrompt;
        await controller.setMessageIncluded(message.id, include: include);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(s[include ? 'play.includedToast' : 'play.excludedToast']),
            ),
          );
        }
      case 'fork':
        await controller.fork(
          message.seq,
          s.t('play.forkDefault', <String, Object?>{'seq': message.seq}),
        );
      case 'delete':
        await controller.deleteMessage(message.id);
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(s['play.messageDeleted']),
            action: SnackBarAction(
              label: s['common.undo'],
              onPressed: () => unawaited(controller.restoreMessage(message.id)),
            ),
          ),
        );
    }
  }

  Future<void> _showMessageHistory(
    Message message,
    PlayController controller,
    AppStrings s,
  ) async {
    final List<MessageRevision> revisions = controller.revisionsOf(message.id);
    if (revisions.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s['play.historyEmpty'])),
      );
      return;
    }
    final MessageRevision? picked = await showDialog<MessageRevision>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['play.history']),
        content: SizedBox(
          width: double.maxFinite,
          child: ListView.separated(
            shrinkWrap: true,
            itemCount: revisions.length,
            separatorBuilder: (_, __) => const Divider(height: 1),
            itemBuilder: (BuildContext context, int index) {
              final MessageRevision revision = revisions[index];
              final String when = DateFormat('MM-dd HH:mm:ss').format(revision.createdAt.toLocal());
              return ListTile(
                dense: true,
                title: Text('$when · ${_revisionReason(s, revision.reason)}'),
                subtitle: Text(
                  revision.content,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                onTap: () => Navigator.of(context).pop(revision),
              );
            },
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(s['common.close']),
          ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    await controller.editMessage(message.id, picked.content);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s['play.historyRestored'])),
      );
    }
  }

  String _revisionReason(AppStrings s, String reason) {
    switch (reason) {
      case 'user edit':
        return s['play.revision.edit'];
      case 'segment edit':
        return s['play.revision.segment'];
      default:
        return reason.isEmpty ? s['play.revision.edit'] : reason;
    }
  }
}

/// First-run card that fills the otherwise blank timeline of a new story.
class _OpeningCard extends StatelessWidget {
  const _OpeningCard({
    required this.strings,
    required this.synopsis,
    required this.scene,
    required this.cast,
    required this.needsSetup,
    required this.greetings,
    required this.onPickGreeting,
  });

  final AppStrings strings;
  final String synopsis;
  final List<_SceneFact> scene;
  final List<Character> cast;
  final bool needsSetup;

  /// Imported openings (first message + alternate greetings). Empty for stories
  /// that never went through a card import, in which case nothing extra shows.
  final List<String> greetings;
  final ValueChanged<String> onPickGreeting;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: scheme.surfaceContainer,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (synopsis.isNotEmpty)
            Text(
              synopsis,
              style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
            ),
          if (scene.isNotEmpty)
            Padding(
              padding: EdgeInsets.only(top: synopsis.isEmpty ? 0 : 14),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  for (final _SceneFact fact in scene)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(fact.icon, size: 14, color: scheme.onSurfaceVariant),
                          const SizedBox(width: 5),
                          Text(fact.label, style: theme.textTheme.labelMedium),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          if (cast.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 14),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    for (final Character c in cast)
                      Padding(
                        padding: const EdgeInsets.only(right: 14),
                        child: SizedBox(
                          width: 56,
                          child: Column(
                            children: <Widget>[
                              ClipOval(
                                child: SizedBox(
                                  width: 38,
                                  height: 38,
                                  child: ArtBox(
                                    path: c.avatarPath,
                                    seed: c.id,
                                    label: c.name,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                c.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.center,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          if (greetings.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    strings['play.greeting.title'],
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 6),
                  for (int i = 0; i < greetings.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: _GreetingTile(
                        text: greetings[i],
                        strings: strings,
                        primary: i == 0,
                        onTap: () => onPickGreeting(greetings[i]),
                      ),
                    ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(top: 14),
            child: Text(
              strings['play.openingHint'],
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
                height: 1.4,
              ),
            ),
          ),
          if (needsSetup)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                strings['play.openingNeedsSetup'],
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.tertiary),
              ),
            ),
        ],
      ),
    );
  }
}

class _GreetingTile extends StatelessWidget {
  const _GreetingTile({
    required this.text,
    required this.strings,
    required this.primary,
    required this.onTap,
  });

  final String text;
  final AppStrings strings;
  final bool primary;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    return Material(
      color: scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    if (primary)
                      Container(
                        margin: const EdgeInsets.only(bottom: 4),
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          strings['play.greeting.primary'],
                          style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary),
                        ),
                      ),
                    Text(
                      text,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(height: 1.45),
                    ),
                  ],
                ),
              ),
              Tooltip(
                message: strings['play.greeting.pick'],
                child: IconButton(
                  visualDensity: VisualDensity.compact,
                  onPressed: onTap,
                  icon: Icon(Icons.arrow_forward, size: 18, color: scheme.primary),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SceneFact {
  const _SceneFact({required this.icon, required this.label});

  final IconData icon;
  final String label;
}

class _PlayHeaderArt extends StatelessWidget {
  const _PlayHeaderArt({required this.storyId, required this.coverPath});

  final String? storyId;
  final String? coverPath;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 28,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          ArtBox(path: coverPath, seed: storyId, blur: 1.2),
          const ArtScrim(top: 0.1, opacity: 0.32),
        ],
      ),
    );
  }
}

/// Paints the story backdrop behind the transcript.
///
/// A missing or unreadable file must degrade to exactly the old flat surface,
/// so the image is only added when [resolveArt] can actually load it.
class _ChatBackdrop extends StatelessWidget {
  const _ChatBackdrop({
    required this.path,
    required this.opacity,
    required this.seed,
    required this.child,
  });

  final String? path;
  final double opacity;
  final String seed;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final String? raw = (path == null || path!.trim().isEmpty) ? null : path;
    if (raw == null || resolveArt(raw) == null) return child;
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        Positioned.fill(
          child: IgnorePointer(
            child: ArtBox(path: raw, seed: seed, fit: BoxFit.cover),
          ),
        ),
        Positioned.fill(
          child: IgnorePointer(
            child: ColoredBox(
              color:
                  Theme.of(context).colorScheme.surface.withValues(alpha: opacity.clamp(0.0, 1.0)),
            ),
          ),
        ),
        Positioned.fill(child: child),
      ],
    );
  }
}

class _CharacterAvatar extends StatelessWidget {
  const _CharacterAvatar({required this.character, required this.fallback, this.seed});

  final Character? character;
  final String fallback;
  final String? seed;

  @override
  Widget build(BuildContext context) {
    return ClipOval(
      child: SizedBox(
        width: 32,
        height: 32,
        child: ArtBox(
          path: character?.avatarPath,
          seed: seed ?? character?.id,
          label: character?.name ?? fallback,
        ),
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({
    required this.message,
    required this.strings,
    required this.onLongPress,
    this.displayContent,
    this.character,
    this.onAvatarLongPress,
  });

  final Message message;

  /// Display-only text after `display` regex rules; DB `message.content` is unchanged.
  final String? displayContent;
  final Character? character;
  final AppStrings strings;
  final VoidCallback onLongPress;

  /// Long-pressing the little round portrait swaps it without leaving the story.
  final VoidCallback? onAvatarLongPress;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final bool isPlayer = message.role == MessageRole.user;

    if (message.kind == MessageKind.systemNote || message.role == MessageRole.system) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Text(
          displayContent ?? message.content,
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
        ),
      );
    }

    final Widget body = GestureDetector(
      onLongPress: onLongPress,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 6),
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
        decoration: BoxDecoration(
          color: isPlayer ? scheme.secondaryContainer : scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (!isPlayer && (message.characterId != null || message.role == MessageRole.narrator))
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  _speakerLabel(message),
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ),
            SelectableText(
              displayContent ?? message.content,
              style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                    color: isPlayer ? scheme.onSecondaryContainer : scheme.onSurface,
                    height: isPlayer ? 1.45 : 1.68,
                  ),
            ),
            if (!isPlayer && message.reasoning.isNotEmpty)
              _ReasoningPanel(reasoning: message.reasoning, strings: strings),
            if (message.imagePaths.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    for (final String path in message.imagePaths)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(10),
                          child: Image.file(
                            File(path),
                            fit: BoxFit.cover,
                            // Decode at screen resolution, not the camera's
                            // 4000px original: chat bubbles are ~400dp wide.
                            cacheWidth: (MediaQuery.of(context).size.width *
                                    MediaQuery.of(context).devicePixelRatio)
                                .ceil(),
                            errorBuilder: (
                              BuildContext context,
                              Object error,
                              StackTrace? stack,
                            ) =>
                                Text(
                              strings.t(
                                'image.failed',
                                <String, Object?>{'error': p.basename(path)},
                              ),
                              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                                    color: scheme.error,
                                  ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            if (!message.includeInPrompt)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(
                  children: <Widget>[
                    Icon(Icons.visibility_off_outlined, size: 13, color: scheme.onSurfaceVariant),
                    const SizedBox(width: 4),
                    Text(
                      strings['play.excludedBadge'],
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                    ),
                  ],
                ),
              ),
            if (message.edited)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  strings['play.edited'],
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                ),
              ),
          ],
        ),
      ),
    );

    final Widget aligned = Align(
      alignment: isPlayer ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * (isPlayer ? 0.82 : 0.86),
        ),
        child: body,
      ),
    );

    final bool withAvatar = !isPlayer && message.role == MessageRole.character;
    if (!withAvatar) return aligned;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        GestureDetector(
          onLongPress: onAvatarLongPress,
          child: _CharacterAvatar(
            character: character,
            seed: message.characterId,
            fallback: _speakerLabel(message),
          ),
        ),
        const SizedBox(width: 6),
        Expanded(child: aligned),
      ],
    );
  }

  String _speakerLabel(Message message) {
    if (message.role == MessageRole.narrator) return strings['play.avg.narratorOption'];
    final Object? name = message.meta['speakerName'];
    if (name is String && name.isNotEmpty) return name;
    return strings['search.character'];
  }
}

String _stageLabel(AppStrings s, TurnStage stage) {
  switch (stage) {
    case TurnStage.preparing:
      return s['play.stage.preparing'];
    case TurnStage.recalling:
      return s['play.stage.recalling'];
    case TurnStage.generating:
      return s['play.stage.generating'];
    case TurnStage.validating:
      return s['play.stage.validating'];
    case TurnStage.committing:
      return s['play.stage.committing'];
  }
}

class _StreamingBubble extends StatelessWidget {
  const _StreamingBubble({
    required this.text,
    required this.strings,
    this.reasoning = '',
    this.speaker,
    this.stageLabel,
  });

  final String text;
  final String reasoning;
  final AppStrings strings;
  final String? speaker;
  final String? stageLabel;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        width: MediaQuery.of(context).size.width * 0.94,
        margin: const EdgeInsets.fromLTRB(12, 0, 12, 6),
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (speaker != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  speaker!,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ),
            if (reasoning.isNotEmpty) _ReasoningPanel(reasoning: reasoning, strings: strings),
            if (stageLabel != null && stageLabel!.isNotEmpty)
              Padding(
                padding: EdgeInsets.only(bottom: text.isEmpty ? 0 : 6),
                child: Row(
                  children: <Widget>[
                    SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 1.6, color: scheme.primary),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      stageLabel!,
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                    ),
                  ],
                ),
              ),
            if (text.isNotEmpty || stageLabel == null)
              Text(
                text.isEmpty ? '…' : text,
                style: Theme.of(context).textTheme.bodyLarge?.copyWith(height: 1.68),
              ),
          ],
        ),
      ),
    );
  }
}

/// Collapsed-by-default chain-of-thought panel. Reasoning is metadata about the
/// reply, not the reply itself, so it never pushes the prose down by default.
class _ReasoningPanel extends StatelessWidget {
  const _ReasoningPanel({required this.reasoning, required this.strings});

  final String reasoning;
  final AppStrings strings;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Theme(
      data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        tilePadding: EdgeInsets.zero,
        childrenPadding: const EdgeInsets.only(bottom: 8),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        title: Text(
          strings['play.reasoning'],
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
        ),
        children: <Widget>[
          SelectableText(
            reasoning,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  height: 1.5,
                ),
          ),
        ],
      ),
    );
  }
}

class PendingPatchCard extends StatelessWidget {
  const PendingPatchCard({
    super.key,
    required this.strings,
    required this.proposal,
    required this.onApply,
    required this.onDiscard,
    this.turn,
    this.state,
  });

  final AppStrings strings;
  final String? proposal;
  final Future<void> Function() onApply;
  final VoidCallback onDiscard;
  final Turn? turn;
  final StoryState? state;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final ThemeData theme = Theme.of(context);
    final List<PatchOp> ops = turn?.patch.ops ?? const <PatchOp>[];
    final List<Map<String, Object?>> issues = _patchIssues(turn);
    final bool hasBlockingIssue =
        issues.any((Map<String, Object?> issue) => issue['severity'] == 'error');
    final Map<String, List<PatchOp>> grouped = <String, List<PatchOp>>{};
    for (final PatchOp op in ops) {
      final List<String> parts = splitPath(op.path);
      final String group = stateGroupKeyOf(parts.isEmpty ? 'other' : parts.first);
      grouped.putIfAbsent(group, () => <PatchOp>[]).add(op);
    }
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.tertiaryContainer,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.rule, size: 18, color: scheme.onTertiaryContainer),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  strings['play.pendingPatch'],
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: scheme.onTertiaryContainer,
                  ),
                ),
              ),
            ],
          ),
          if (ops.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            for (final MapEntry<String, List<PatchOp>> group in grouped.entries) ...<Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 4, bottom: 2),
                child: Text(
                  kStateGroupLabels[group.key] ?? group.key,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onTertiaryContainer.withValues(alpha: 0.8),
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              for (final PatchOp op in group.value) _opRow(context, op),
            ],
            Material(
              type: MaterialType.transparency,
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                childrenPadding: EdgeInsets.zero,
                title: Text(
                  strings['play.patchAdvanced'],
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onTertiaryContainer.withValues(alpha: 0.75),
                  ),
                ),
                children: <Widget>[
                  Align(
                    alignment: Alignment.centerLeft,
                    child: SelectableText(
                      turn!.patch.toJson().toString(),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onTertiaryContainer,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ] else if (proposal != null) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              proposal!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onTertiaryContainer,
                height: 1.5,
              ),
            ),
          ],
          if (issues.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            for (final Map<String, Object?> issue in issues)
              Padding(
                padding: const EdgeInsets.only(bottom: 3),
                child: Text(
                  '${issue['severity'] ?? 'warning'} · ${issue['code'] ?? 'validation'}: '
                  '${issue['message'] ?? ''}',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: issue['severity'] == 'error'
                        ? scheme.error
                        : scheme.onTertiaryContainer.withValues(alpha: 0.85),
                  ),
                ),
              ),
          ],
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: <Widget>[
              TextButton(onPressed: onDiscard, child: Text(strings['play.discardPatch'])),
              const SizedBox(width: 8),
              FilledButton.tonal(
                onPressed: hasBlockingIssue ? null : onApply,
                child: Text(strings['play.applyPatch']),
              ),
            ],
          ),
        ],
      ),
    );
  }

  List<Map<String, Object?>> _patchIssues(Turn? turn) {
    if (turn == null || turn.traceJson.trim().isEmpty) return const <Map<String, Object?>>[];
    try {
      final Object? decoded = jsonDecode(turn.traceJson);
      if (decoded is! Map) return const <Map<String, Object?>>[];
      final Object? validation = decoded['patchValidation'];
      if (validation is! Map) return const <Map<String, Object?>>[];
      final Object? issues = validation['issues'];
      if (issues is! List) return const <Map<String, Object?>>[];
      return <Map<String, Object?>>[
        for (final Object? entry in issues)
          if (entry is Map) entry.map((Object? k, Object? v) => MapEntry(k.toString(), v)),
      ];
    } on FormatException {
      return const <Map<String, Object?>>[];
    }
  }

  Widget _opRow(BuildContext context, PatchOp op) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final Object? before = state?.read(op.path);
    String afterText;
    switch (op.kind) {
      case PatchKind.remove:
        afterText = strings['play.patchRemoved'];
      case PatchKind.increment:
        final num base = before is num ? before : 0;
        final num delta = op.value is num ? op.value! as num : 0;
        afterText = formatStateValue(base + delta);
      case PatchKind.append:
      case PatchKind.appendUnique:
        final List<Object?> list = before is List ? List<Object?>.of(before) : <Object?>[];
        if (op.kind == PatchKind.append || !list.contains(op.value)) list.add(op.value);
        afterText = formatStateValue(list);
      case PatchKind.set:
      case PatchKind.merge:
        afterText = formatStateValue(op.value);
    }
    final String beforeText = formatStateValue(before);
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '${op.kind.name} ${op.path}',
            style: theme.textTheme.labelSmall?.copyWith(color: scheme.onTertiaryContainer),
          ),
          Text(
            '$beforeText → $afterText',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onTertiaryContainer,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (op.reason.isNotEmpty || op.evidence.isNotEmpty)
            Text(
              <String>[
                if (op.reason.isNotEmpty) op.reason,
                if (op.evidence.isNotEmpty) '“${op.evidence}”',
              ].join(' · '),
              style: theme.textTheme.labelSmall?.copyWith(
                color: scheme.onTertiaryContainer.withValues(alpha: 0.75),
              ),
            ),
        ],
      ),
    );
  }
}

class PendingCastCard extends StatelessWidget {
  const PendingCastCard({
    super.key,
    required this.strings,
    required this.proposal,
    required this.onAccept,
    required this.onDismiss,
  });

  final AppStrings strings;
  final CastProposal proposal;
  final void Function(CastProposalDraft draft) onAccept;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final CastProposalDraft d = proposal.draft;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.person_add_alt_1, size: 18, color: scheme.onSecondaryContainer),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  strings['play.castProposalTitle'],
                  style: theme.textTheme.titleSmall?.copyWith(color: scheme.onSecondaryContainer),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            '${d.name}${d.role.isEmpty ? '' : ' · ${d.role}'} · '
            '${strings.t('world.importanceShort', <String, Object?>{'n': '${d.importance}'})}',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: scheme.onSecondaryContainer,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (d.persona.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                d.persona,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSecondaryContainer),
              ),
            ),
          if (d.appearance.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '${strings['card.appearance']}: ${d.appearance}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSecondaryContainer),
              ),
            ),
          if (d.speechStyle.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                '${strings['play.castSpeech']}: ${d.speechStyle}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSecondaryContainer),
              ),
            ),
          if (d.evidence.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Material(
                type: MaterialType.transparency,
                child: ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  childrenPadding: EdgeInsets.zero,
                  initiallyExpanded: true,
                  title: Text(
                    strings['play.castEvidence'],
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSecondaryContainer.withValues(alpha: 0.8),
                    ),
                  ),
                  children: <Widget>[
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Text(
                          '“${d.evidence}”',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSecondaryContainer,
                            fontStyle: FontStyle.italic,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: <Widget>[
              TextButton(onPressed: onDismiss, child: Text(strings['play.castDismiss'])),
              const SizedBox(width: 6),
              TextButton(
                onPressed: () async {
                  final CastProposalDraft? edited = await showDialog<CastProposalDraft>(
                    context: context,
                    builder: (BuildContext context) => _CastEditDialog(strings: strings, draft: d),
                  );
                  if (edited != null) onAccept(edited);
                },
                child: Text(strings['statusBar.editField']),
              ),
              const SizedBox(width: 6),
              FilledButton.tonal(
                onPressed: () => onAccept(d),
                child: Text(strings['play.castAccept']),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CastEditDialog extends StatefulWidget {
  const _CastEditDialog({required this.strings, required this.draft});

  final AppStrings strings;
  final CastProposalDraft draft;

  @override
  State<_CastEditDialog> createState() => _CastEditDialogState();
}

class _CastEditDialogState extends State<_CastEditDialog> {
  late final TextEditingController _name = TextEditingController(text: widget.draft.name);
  late final TextEditingController _role = TextEditingController(text: widget.draft.role);
  late final TextEditingController _persona = TextEditingController(text: widget.draft.persona);
  late final TextEditingController _aliases =
      TextEditingController(text: widget.draft.aliases.join(', '));
  late int _importance = widget.draft.importance;

  @override
  void dispose() {
    _name.dispose();
    _role.dispose();
    _persona.dispose();
    _aliases.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = widget.strings;
    return AlertDialog(
      title: Text(s['play.castAccept']),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            TextField(
              controller: _name,
              decoration: InputDecoration(labelText: s['card.name']),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _role,
              decoration: InputDecoration(labelText: s['card.role']),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _persona,
              maxLines: 4,
              decoration: InputDecoration(labelText: s['card.description']),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _aliases,
              decoration: InputDecoration(labelText: s['world.aliases']),
            ),
            const SizedBox(height: 8),
            Row(
              children: <Widget>[
                const Expanded(child: SizedBox()),
                IconButton(
                  onPressed: _importance > 1 ? () => setState(() => _importance -= 1) : null,
                  icon: const Icon(Icons.remove_circle_outline),
                ),
                Text('$_importance/5'),
                IconButton(
                  onPressed: _importance < 5 ? () => setState(() => _importance += 1) : null,
                  icon: const Icon(Icons.add_circle_outline),
                ),
              ],
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s['common.cancel']),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(widget.draft.copyWith(
            name: _name.text.trim(),
            role: _role.text.trim(),
            persona: _persona.text.trim(),
            aliases: _aliases.text
                .split(RegExp(r'[,，]'))
                .map((String e) => e.trim())
                .where((String e) => e.isNotEmpty)
                .toList(growable: false),
            importance: _importance,
          )),
          child: Text(s['common.save']),
        ),
      ],
    );
  }
}

class _SuggestionRow extends StatelessWidget {
  const _SuggestionRow({required this.items, required this.onPick, this.onEdit});

  final List<String> items;
  final ValueChanged<String> onPick;

  /// Long-press: fill the composer instead of sending immediately.
  final ValueChanged<String>? onEdit;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 42,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        itemCount: items.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (BuildContext context, int index) => GestureDetector(
          onLongPress: onEdit == null ? null : () => onEdit!(items[index]),
          child: ActionChip(
            label: Text(items[index], maxLines: 1, overflow: TextOverflow.ellipsis),
            onPressed: () => onPick(items[index]),
          ),
        ),
      ),
    );
  }
}

class _Composer extends StatelessWidget {
  const _Composer({
    required this.controller,
    required this.directorController,
    required this.directorOpen,
    required this.onToggleDirector,
    required this.focusNode,
    required this.busy,
    required this.streaming,
    required this.ready,
    required this.canSend,
    required this.strings,
    required this.onSend,
    required this.onStop,
    required this.onPreview,
  });

  final TextEditingController controller;

  /// OOC "director's note": applies to the next turn only, never stored as a
  /// transcript message.
  final TextEditingController directorController;
  final bool directorOpen;
  final VoidCallback onToggleDirector;
  final FocusNode focusNode;
  final bool busy;
  final bool streaming;

  /// False until the session loads; the whole composer is inert then.
  final bool ready;

  /// False when no text provider is configured, so sending can only fail.
  final bool canSend;
  final AppStrings strings;
  final Future<void> Function() onSend;
  final VoidCallback onStop;
  final VoidCallback onPreview;

  @override
  Widget build(BuildContext context) {
    final String? blocked =
        canSend ? null : (ready ? strings['play.needsSetup'] : strings['play.notReady']);
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.enter, control: true): () => onSend(),
        const SingleActivator(LogicalKeyboardKey.enter, meta: true): () => onSend(),
      },
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (directorOpen)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 2),
                child: TextField(
                  controller: directorController,
                  minLines: 2,
                  maxLines: 4,
                  style: Theme.of(context).textTheme.bodySmall,
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: strings['play.ooc.label'],
                    hintText: strings['play.ooc.hint'],
                    border: const OutlineInputBorder(),
                  ),
                ),
              ),
            QuickSymbolsBar(controller: controller, strings: strings, enabled: ready),
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 4, 12, 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: <Widget>[
                  IconButton(
                    tooltip: strings['play.ooc.label'],
                    isSelected: directorOpen,
                    icon: const Icon(Icons.sticky_note_2_outlined),
                    onPressed: onToggleDirector,
                  ),
                  IconButton(
                    tooltip: strings['play.preview'],
                    icon: const Icon(Icons.visibility_outlined),
                    onPressed: onPreview,
                  ),
                  Expanded(
                    child: TextField(
                      controller: controller,
                      focusNode: focusNode,
                      enabled: ready,
                      minLines: 1,
                      maxLines: 5,
                      textInputAction: TextInputAction.newline,
                      decoration: InputDecoration(hintText: strings['play.inputHint']),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Tooltip(
                    message: blocked ?? (busy ? strings['play.stop'] : strings['play.send']),
                    child: IconButton.filled(
                      style: IconButton.styleFrom(minimumSize: const Size(44, 44)),
                      icon: Icon(busy ? Icons.stop : Icons.arrow_upward),
                      onPressed: busy ? onStop : (canSend ? () => onSend() : null),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({
    required this.message,
    required this.onDismiss,
    this.title,
    this.retryLabel = '',
    this.retryLabelOverride,
    this.onRetry,
  });

  final String message;

  /// Localised failure category, shown above the raw (redacted) detail.
  final String? title;
  final VoidCallback onDismiss;
  final String retryLabel;
  final String? retryLabelOverride;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      color: scheme.errorContainer,
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (title != null && title!.isNotEmpty)
                  Text(
                    title!,
                    style: TextStyle(
                      color: scheme.onErrorContainer,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                Text(
                  message,
                  style: TextStyle(color: scheme.onErrorContainer),
                ),
              ],
            ),
          ),
          if (onRetry != null)
            TextButton(
              style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
              onPressed: onRetry,
              child: Text(
                retryLabelOverride ?? retryLabel,
                style: TextStyle(color: scheme.onErrorContainer),
              ),
            ),
          IconButton(
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            icon: Icon(Icons.close, color: scheme.onErrorContainer, size: 18),
            onPressed: onDismiss,
          ),
        ],
      ),
    );
  }
}

class _SetupBanner extends StatelessWidget {
  const _SetupBanner({required this.strings, required this.onOpenSettings});

  final AppStrings strings;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      color: scheme.secondaryContainer,
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
      child: Row(
        children: <Widget>[
          Icon(Icons.key_off_outlined, size: 18, color: scheme.onSecondaryContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              strings['play.needsSetupShort'],
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              softWrap: true,
              style: TextStyle(color: scheme.onSecondaryContainer),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: onOpenSettings,
            child: Text(strings['play.goSettings']),
          ),
        ],
      ),
    );
  }
}

class _PreviewSheet extends StatelessWidget {
  const _PreviewSheet({required this.prompt, required this.strings, this.sampling});

  final CompiledPrompt? prompt;
  final AppStrings strings;
  final SamplingPlan? sampling;

  String _roleLabel(String role) {
    switch (role) {
      case 'system':
        return strings['play.previewRole.system'];
      case 'user':
        return strings['play.previewRole.user'];
      case 'assistant':
        return strings['play.previewRole.assistant'];
      default:
        return role;
    }
  }

  Future<void> _copyAll(BuildContext context) async {
    final CompiledPrompt? p = prompt;
    if (p == null) return;
    final String text = p.messages
        .asMap()
        .entries
        .map((MapEntry<int, PromptMessage> e) =>
            '#${e.key + 1} ${_roleLabel(e.value.role)}\n${e.value.content}')
        .join('\n\n');
    await Clipboard.setData(ClipboardData(text: text));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(strings['play.previewCopied'])),
    );
  }

  String _samplingFieldLabel(SamplingField field) => switch (field) {
        SamplingField.temperature => strings['sampling.field.temperature'],
        SamplingField.topP => strings['sampling.field.topP'],
        SamplingField.frequencyPenalty => strings['sampling.field.frequencyPenalty'],
        SamplingField.presencePenalty => strings['sampling.field.presencePenalty'],
        SamplingField.minP => strings['sampling.field.minP'],
        SamplingField.stopSequences => strings['sampling.field.stopSequences'],
        SamplingField.maxOutputTokens => strings['sampling.field.maxOutputTokens'],
      };

  String _samplingValueLabel(SamplingField field, SamplingPlan plan) {
    switch (field) {
      case SamplingField.temperature:
        return plan.temperature.toStringAsFixed(2);
      case SamplingField.topP:
        return plan.topP.toStringAsFixed(2);
      case SamplingField.frequencyPenalty:
        return (plan.frequencyPenalty ?? 0).toStringAsFixed(2);
      case SamplingField.presencePenalty:
        return (plan.presencePenalty ?? 0).toStringAsFixed(2);
      case SamplingField.minP:
        return (plan.minP ?? 0).toStringAsFixed(2);
      case SamplingField.stopSequences:
        return '${SamplingPlan.maxStopSequences}';
      case SamplingField.maxOutputTokens:
        return '${plan.maxTokens}';
    }
  }

  List<String> _samplingNotes(SamplingPlan plan) {
    final List<String> notes = <String>[];
    for (final SamplingField field in plan.ignored) {
      notes.add(strings.t('sampling.note.ignored', <String, Object?>{
        'field': _samplingFieldLabel(field),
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
          'field': _samplingFieldLabel(field),
          'value': _samplingValueLabel(field, plan),
        }));
      }
    }
    return notes;
  }

  Widget _samplingRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 132,
            child: Text(label, style: const TextStyle(fontSize: 12)),
          ),
          Expanded(
            child: SelectableText(
              value,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }

  Widget _samplingPanel(BuildContext context) {
    final SamplingPlan? plan = sampling;
    if (plan == null) return const SizedBox.shrink();
    final String notSent = strings['sampling.notSent'];
    final String off = strings['sampling.off'];
    final List<String> notes = _samplingNotes(plan);
    final ColorScheme scheme = Theme.of(context).colorScheme;
    String optional(double? value, bool disabled, bool zeroMeaningOff) {
      if (disabled) return notSent;
      if (value == null) return zeroMeaningOff ? off : notSent;
      return value.toStringAsFixed(2);
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            strings['sampling.title'],
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 6),
          _samplingRow(
            strings['sampling.field.temperature'],
            plan.sendsTemperature ? plan.temperature.toStringAsFixed(2) : notSent,
          ),
          _samplingRow(
            strings['sampling.field.topP'],
            plan.sendsTopP ? plan.topP.toStringAsFixed(2) : notSent,
          ),
          _samplingRow(
            strings[plan.sendsMaxCompletionTokens
                ? 'sampling.field.maxCompletionTokens'
                : 'sampling.field.maxOutputTokens'],
            '${plan.maxTokens}',
          ),
          _samplingRow(
            strings['sampling.field.frequencyPenalty'],
            optional(
              plan.frequencyPenalty,
              plan.disabled.contains(SamplingField.frequencyPenalty),
              true,
            ),
          ),
          _samplingRow(
            strings['sampling.field.presencePenalty'],
            optional(
              plan.presencePenalty,
              plan.disabled.contains(SamplingField.presencePenalty),
              true,
            ),
          ),
          _samplingRow(
            strings['sampling.field.minP'],
            optional(plan.minP, plan.disabled.contains(SamplingField.minP), true),
          ),
          _samplingRow(
            strings['sampling.field.stopSequences'],
            plan.disabled.contains(SamplingField.stopSequences)
                ? notSent
                : (plan.stopSequences.isEmpty ? off : plan.stopSequences.join(' | ')),
          ),
          if (notes.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            for (final String note in notes)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  '· $note',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.error,
                      ),
                ),
              ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final CompiledPrompt? p = prompt;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.7,
      builder: (BuildContext context, ScrollController scroll) {
        if (p == null) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(strings['play.previewEmpty']),
            ),
          );
        }
        final GenerationTrace trace = p.trace;
        return ListView(
          controller: scroll,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    strings.t('play.previewUsage', <String, Object?>{
                      'used': trace.usedTokens,
                      'budget': trace.budgetTokens,
                    }),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                IconButton(
                  tooltip: strings['play.previewCopy'],
                  icon: const Icon(Icons.copy_all, size: 20),
                  onPressed: () => _copyAll(context),
                ),
              ],
            ),
            if (trace.warnings.isNotEmpty) ...<Widget>[
              const SizedBox(height: 6),
              Text(
                trace.warnings.join('\n'),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
            const SizedBox(height: 12),
            _samplingPanel(context),
            for (final TraceEntry entry in trace.entries)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(_decisionIcon(entry.decision), size: 18),
                title: Text('${entry.section.label} · ${entry.source}'),
                subtitle: Text(
                  '${entry.decision.name} · ${entry.tokens}/${entry.originalTokens} tokens'
                  '${entry.note == null ? '' : ' · ${entry.note}'}',
                ),
              ),
            const Divider(height: 24),
            for (int i = 0; i < p.messages.length; i++)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '#${i + 1} ${_roleLabel(p.messages[i].role)}',
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                      const SizedBox(height: 6),
                      SelectableText(
                        p.messages[i].content,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(height: 1.5),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  IconData _decisionIcon(BlockDecision decision) {
    switch (decision) {
      case BlockDecision.kept:
        return Icons.check_circle_outline;
      case BlockDecision.trimmed:
        return Icons.content_cut;
      case BlockDecision.overflow:
        return Icons.priority_high;
      case BlockDecision.dropped:
        return Icons.remove_circle_outline;
    }
  }
}
