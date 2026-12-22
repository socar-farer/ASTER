// Scroll-style AVG reading surface: prose renders as book pages, dialogue as
// character cards. One message's segments are laid out here so play_page does
// not have to know about the narration/dialogue split.
import 'dart:io';

import 'package:flutter/material.dart';

import '../../../core/domain/message.dart';
import '../../../core/domain/narrative_segments.dart';
import '../../../core/domain/story.dart';
import '../../../core/domain/world.dart';
import '../../../l10n/strings.dart';
import '../../art/art.dart';

/// Named reading colour themes stored in `StorySettings.readingTheme`.
///
/// `0` keeps the app's dark scheme; the other indices paint the transcript in a
/// light paper tone (easier on the eyes in daylight) or pure black for night
/// reading. The palette only changes colours, never legibility: every surface
/// keeps at least 4.5:1 contrast against its foreground.
class ReadingPalette {
  const ReadingPalette({required this.background, required this.scheme});

  final Color background;

  /// Scheme handed to the transcript subtree so existing bubble/card widgets
  /// pick up the reading theme without per-widget conditionals.
  final ColorScheme scheme;

  static const int defaultTheme = 0;
  static const int sepiaTheme = 1;
  static const int greenTheme = 2;
  static const int nightTheme = 3;

  static const List<int> allThemes = <int>[
    defaultTheme,
    sepiaTheme,
    greenTheme,
    nightTheme,
  ];

  static ReadingPalette? forTheme(int index, ColorScheme base) {
    switch (index) {
      case sepiaTheme:
        const Color bg = Color(0xFFF3E9D2);
        return ReadingPalette(
          background: bg,
          scheme: base.copyWith(
            brightness: Brightness.light,
            surface: bg,
            onSurface: const Color(0xFF2E2418),
            surfaceContainerLowest: const Color(0xFFFBF4E5),
            surfaceContainerLow: const Color(0xFFFFF9EE),
            surfaceContainer: const Color(0xFFF7EEDB),
            surfaceContainerHigh: const Color(0xFFEFE4CC),
            surfaceContainerHighest: const Color(0xFFE6D9BF),
            onSurfaceVariant: const Color(0xFF6A5C49),
            outline: const Color(0xFFBFAE8F),
            outlineVariant: const Color(0xFFD8CBB3),
            primary: const Color(0xFF8B5A2B),
            onPrimary: const Color(0xFFFFFFFF),
            primaryContainer: const Color(0xFFEAD7B7),
            onPrimaryContainer: const Color(0xFF3B2814),
            secondary: const Color(0xFF7A6A50),
            onSecondary: const Color(0xFFFFFFFF),
            secondaryContainer: const Color(0xFFE8DAC0),
            onSecondaryContainer: const Color(0xFF2E2418),
            tertiary: const Color(0xFF5E7354),
            onTertiary: const Color(0xFFFFFFFF),
            tertiaryContainer: const Color(0xFFDCE7D4),
            onTertiaryContainer: const Color(0xFF1E2A19),
            error: const Color(0xFFA33A2A),
            onError: const Color(0xFFFFFFFF),
            errorContainer: const Color(0xFFF5D7D2),
            onErrorContainer: const Color(0xFF5B1A12),
          ),
        );
      case greenTheme:
        const Color bg = Color(0xFFDDE7D6);
        return ReadingPalette(
          background: bg,
          scheme: base.copyWith(
            brightness: Brightness.light,
            surface: bg,
            onSurface: const Color(0xFF20301C),
            surfaceContainerLowest: const Color(0xFFF3F8F0),
            surfaceContainerLow: const Color(0xFFEAF2E5),
            surfaceContainer: const Color(0xFFE2ECDC),
            surfaceContainerHigh: const Color(0xFFD6E2CF),
            surfaceContainerHighest: const Color(0xFFCAD8C2),
            onSurfaceVariant: const Color(0xFF4F6148),
            outline: const Color(0xFF93A68A),
            outlineVariant: const Color(0xFFBCCBB4),
            primary: const Color(0xFF4F6F45),
            onPrimary: const Color(0xFFFFFFFF),
            primaryContainer: const Color(0xFFCFE0C6),
            onPrimaryContainer: const Color(0xFF172512),
            secondary: const Color(0xFF5B6B52),
            onSecondary: const Color(0xFFFFFFFF),
            secondaryContainer: const Color(0xFFD2E0CA),
            onSecondaryContainer: const Color(0xFF20301C),
            tertiary: const Color(0xFF4C6B68),
            onTertiary: const Color(0xFFFFFFFF),
            tertiaryContainer: const Color(0xFFCDE1DE),
            onTertiaryContainer: const Color(0xFF162927),
            error: const Color(0xFF9E3B2E),
            onError: const Color(0xFFFFFFFF),
            errorContainer: const Color(0xFFF2D6D1),
            onErrorContainer: const Color(0xFF54180F),
          ),
        );
      case nightTheme:
        const Color bg = Color(0xFF000000);
        return ReadingPalette(
          background: bg,
          scheme: base.copyWith(
            brightness: Brightness.dark,
            surface: bg,
            onSurface: const Color(0xFFE6E2DA),
            surfaceContainerLowest: const Color(0xFF000000),
            surfaceContainerLow: const Color(0xFF0C0C0C),
            surfaceContainer: const Color(0xFF121212),
            surfaceContainerHigh: const Color(0xFF1A1A1A),
            surfaceContainerHighest: const Color(0xFF242424),
            onSurfaceVariant: const Color(0xFFA7A196),
            outline: const Color(0xFF4A4741),
            outlineVariant: const Color(0xFF2E2C28),
            primary: const Color(0xFFB8C7B5),
            onPrimary: const Color(0xFF182015),
            primaryContainer: const Color(0xFF2B3A2A),
            onPrimaryContainer: const Color(0xFFD6E4D3),
            secondary: const Color(0xFFBFC5B8),
            onSecondary: const Color(0xFF1B1F18),
            secondaryContainer: const Color(0xFF2A2F27),
            onSecondaryContainer: const Color(0xFFE2E6DD),
            tertiary: const Color(0xFFB9C6C1),
            onTertiary: const Color(0xFF1A2422),
            tertiaryContainer: const Color(0xFF243331),
            onTertiaryContainer: const Color(0xFFD5E1DD),
            error: const Color(0xFFE08A80),
            onError: const Color(0xFF3B0905),
            errorContainer: const Color(0xFF4A1F1B),
            onErrorContainer: const Color(0xFFF0C8C3),
          ),
        );
      default:
        return null;
    }
  }
}

/// Typography knobs the reader may change, resolved once per message list.
class ReadingStyle {
  const ReadingStyle({required this.fontScale, required this.lineHeight, required this.paragraphSpacing});

  factory ReadingStyle.fromSettings(StorySettings settings) {
    return ReadingStyle(
      fontScale: settings.narrationFontScale.clamp(0.8, 1.6).toDouble(),
      lineHeight: settings.narrationLineHeight.clamp(1.4, 2.6).toDouble(),
      paragraphSpacing: settings.narrationParagraphSpacing.clamp(0.0, 2.0).toDouble(),
    );
  }

  final double fontScale;
  final double lineHeight;
  final double paragraphSpacing;

  TextStyle narrationStyle(ThemeData theme) {
    final TextStyle? base = theme.textTheme.bodyLarge;
    final double size = (base?.fontSize ?? 16) * fontScale;
    return (base ?? const TextStyle()).copyWith(
      fontSize: size,
      height: lineHeight,
      // A serif face reads like a printed page; the fallback chain keeps CJK
      // glyphs from dropping to a mismatched sans on Android.
      fontFamily: 'serif',
      fontFamilyFallback: const <String>['Noto Serif CJK SC', 'Noto Serif SC', 'Noto Serif', 'serif'],
      color: theme.colorScheme.onSurface,
    );
  }

  double get blockGap => 10 + 6 * paragraphSpacing;
}

/// A full assistant message in scroll-AVG form.
///
/// Falls back to plain prose when the message predates the segment contract
/// (0.1.0 rows, image messages), so old branches keep rendering.
class AvgMessageView extends StatelessWidget {
  const AvgMessageView({
    super.key,
    required this.message,
    required this.cast,
    required this.settings,
    required this.strings,
    this.onLongPressAt,
    this.displayTransform,
  });

  final Message message;

  /// Resolves `segment.speakerId` to a portrait; keyed by character id.
  final Map<String, Character> cast;
  final StorySettings settings;
  final AppStrings strings;

  /// Long-press on one block; `null` means the message has no segments and the
  /// whole prose was pressed.
  final void Function(int? segmentIndex)? onLongPressAt;

  /// Display-only plugin transformation. Applied when rendering, never written
  /// back to the message, so a plugin cannot rewrite the transcript.
  final String Function(String)? displayTransform;

  String _display(String text) => displayTransform?.call(text) ?? text;

  @override
  Widget build(BuildContext context) {
    final ReadingStyle style = ReadingStyle.fromSettings(settings);
    final List<NarrativeSegment> segments = message.segments;
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (!message.includeInPrompt)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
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
          if (message.reasoning.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: ThinkingStrip(
                reasoning: message.reasoning,
                label: strings['play.avg.thinking'],
              ),
            ),
          if (segments.isEmpty)
            GestureDetector(
              onLongPress: onLongPressAt == null ? null : () => onLongPressAt!(null),
              child: Text(_display(message.content), style: style.narrationStyle(Theme.of(context))),
            )
          else
            for (int i = 0; i < segments.length; i++)
              Padding(
                padding: EdgeInsets.only(bottom: i == segments.length - 1 ? 0 : style.blockGap),
                child: segments[i].isDialogue
                    ? DialogueCard(
                        segment: NarrativeSegment(
                          kind: SegmentKind.dialogue,
                          text: _display(segments[i].text),
                          speakerId: segments[i].speakerId,
                          speakerName: segments[i].speakerName,
                          emotion: segments[i].emotion,
                        ),
                        character: segments[i].speakerId == null
                            ? null
                            : cast[segments[i].speakerId],
                        strings: strings,
                        onLongPress: onLongPressAt == null ? null : () => onLongPressAt!(i),
                      )
                    : GestureDetector(
                        onLongPress: onLongPressAt == null ? null : () => onLongPressAt!(i),
                        child: Text(
                          _display(segments[i].text),
                          style: style.narrationStyle(Theme.of(context)),
                        ),
                      ),
              ),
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
                          // Paths are absolute files written by the image sheet.
                          File(path),
                          fit: BoxFit.cover,
                          // Decode at screen resolution instead of the full
                          // generated original; the reader is one column wide.
                          cacheWidth: (MediaQuery.of(context).size.width *
                                  MediaQuery.of(context).devicePixelRatio)
                              .ceil(),
                          errorBuilder: (BuildContext context, Object error, StackTrace? stack) =>
                              Text(
                            strings.t('image.failed', <String, Object?>{'error': path}),
                            style: TextStyle(color: scheme.error),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          if (message.edited)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                strings['play.edited'],
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
              ),
            ),
        ],
      ),
    );
  }
}

/// One spoken line: portrait, name, an accent rail, and the line in quotes.
class DialogueCard extends StatelessWidget {
  const DialogueCard({
    super.key,
    required this.segment,
    required this.strings,
    this.character,
    this.onLongPress,
  });

  final NarrativeSegment segment;
  final Character? character;
  final AppStrings strings;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final String name = segment.speakerName ?? character?.name ?? strings['play.avg.narratorOption'];
    final Color tint = characterTint(
      character: character,
      fallbackKey: segment.speakerId ?? name,
      scheme: scheme,
    );

    return GestureDetector(
      onLongPress: onLongPress,
      child: Container(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
          border: Border(left: BorderSide(color: tint, width: 2)),
        ),
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                SizedBox(
                  width: 40,
                  height: 40,
                  child: ClipOval(
                    child: ArtBox(
                      path: character?.avatarPath,
                      seed: segment.speakerId ?? name,
                      label: name,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        name,
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: tint,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if ((segment.emotion ?? '').trim().isNotEmpty)
                        Text(
                          segment.emotion!.trim(),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '「${segment.text.trim()}」',
              style: theme.textTheme.bodyLarge?.copyWith(
                height: 1.62,
                color: scheme.onSurface,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Collapsible provider reasoning. Display-only: it never enters the prompt.
class ThinkingStrip extends StatefulWidget {
  const ThinkingStrip({super.key, required this.reasoning, required this.label});

  final String reasoning;
  final String label;

  @override
  State<ThinkingStrip> createState() => _ThinkingStripState();
}

class _ThinkingStripState extends State<ThinkingStrip> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => setState(() => _open = !_open),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Row(
                children: <Widget>[
                  Icon(
                    _open ? Icons.expand_less : Icons.expand_more,
                    size: 16,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    widget.label,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (_open)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
              child: SelectableText(
                widget.reasoning.trim(),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  height: 1.5,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Stable per-speaker accent: a stored `Character.themeColor` wins, otherwise
/// the same name always gets the same hue, even when no character row exists.
Color characterTint({
  Character? character,
  required String fallbackKey,
  required ColorScheme scheme,
}) {
  final int? themed = character?.themeColor;
  if (themed != null) return Color(themed);
  final String key = fallbackKey;
  if (key.isEmpty) return scheme.primary;
  int hash = 0x811c9dc5;
  for (final int unit in key.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0x7fffffff;
  }
  final double hue = (hash % 360).toDouble();
  return HSLColor.fromAHSL(1, hue, 0.45, 0.62).toColor();
}
