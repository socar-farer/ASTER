// Cast ribbon above the transcript: who is on stage right now, and who was
// picked to speak on the next turn. Presence is a view-only concern, so nothing
// here writes to the database.
import 'package:flutter/material.dart';

import '../../../core/domain/world.dart';
import '../../../l10n/strings.dart';
import '../../art/art.dart';

class PresenceBar extends StatelessWidget {
  const PresenceBar({
    super.key,
    required this.cast,
    required this.awayCharacterIds,
    required this.strings,
    required this.onToggle,
    required this.onPin,
    this.pinned,
  });

  final List<Character> cast;
  final Set<String> awayCharacterIds;
  final Character? pinned;
  final AppStrings strings;
  final ValueChanged<Character> onToggle;
  final ValueChanged<Character> onPin;

  @override
  Widget build(BuildContext context) {
    if (cast.isEmpty) return const SizedBox.shrink();
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final List<Widget> chips = <Widget>[
      for (final Character character in cast)
        Padding(
          padding: const EdgeInsets.only(right: 6),
          child: Tooltip(
            message: strings['play.presence.hint'],
            child: GestureDetector(
              onLongPress: () => onPin(character),
              child: ChoiceChip(
              selected: !awayCharacterIds.contains(character.id),
              onSelected: (_) => onToggle(character),
              avatar: SizedBox(
                width: 20,
                height: 20,
                child: ClipOval(
                  child: ArtBox(
                    path: character.avatarPath,
                    seed: character.id,
                    label: character.name,
                  ),
                ),
              ),
              label: Text(
                character.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: awayCharacterIds.contains(character.id)
                          ? scheme.onSurfaceVariant
                          : null,
                    ),
              ),
            ),
          ),
        ),
        ),
      if (pinned != null)
        Padding(
          padding: const EdgeInsets.only(right: 6),
          child: InputChip(
            avatar: Icon(Icons.mic_none, size: 16, color: scheme.primary),
            label: Text(strings.t('play.presence.pinned', <String, Object?>{'name': pinned!.name})),
            onDeleted: () => onPin(pinned!),
            deleteButtonTooltipMessage: strings['play.presence.clear'],
          ),
        ),
    ];
    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        children: chips,
      ),
    );
  }
}
