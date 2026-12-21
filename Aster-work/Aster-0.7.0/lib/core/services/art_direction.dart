/// One art direction for the whole app.
///
/// The bundled illustration set and anything the player generates in-session
/// must read as the same world, otherwise a story page collects mismatched
/// styles frame by frame. Prompts are therefore composed from a shared style
/// clause plus the scene specifics, instead of being typed freehand.
library;

/// Style clause appended to every illustration prompt.
const String kArtStyle =
    'painterly illustration, 1927 southern Chinese fog harbour noir, heavy '
    'oil-paint brushwork, muted teal and ochre palette with oxblood accents, '
    'volumetric fog, rain-slick surfaces, cinematic chiaroscuro lighting, '
    'fine film grain';

/// What must never appear. Model type renders Japanese glyphs, so text is
/// banned explicitly rather than left to chance.
const String kArtNegative =
    'text, letters, chinese characters, watermark, signature, logo, caption, '
    'blurry, lowres, oversaturated, cartoon, anime, plastic, modern city, cars, '
    'neon, extra limbs, deformed hands, extra fingers';

/// Camera/framing clauses for the three shapes the UI actually displays.
enum ArtFrame {
  /// 16:9 banner — world and story shelf cards.
  banner(832, 480, 'wide establishing shot, cinematic 16:9 composition'),

  /// 2:3 poster — story detail, key visual.
  poster(832, 1216, 'vertical poster composition, 2:3 aspect'),

  /// 1:1 — character portraits and the app emblem.
  portrait(1024, 1024, 'half-body character portrait, square framing, '
      'subject centred, shallow depth of field');

  const ArtFrame(this.width, this.height, this.clause);

  final int width;
  final int height;
  final String clause;
}

/// Builds a prompt for a scene illustration.
///
/// [scene] is the factual content (what is happening, where). [subject] names
/// whoever should dominate the frame, if anyone. [mood] is a short emotional
/// note, not a second paragraph of description.
String buildIllustrationPrompt({
  required String scene,
  ArtFrame frame = ArtFrame.banner,
  String? subject,
  String? mood,
}) {
  final StringBuffer out = StringBuffer();
  if (subject != null && subject.trim().isNotEmpty) {
    out.write('${subject.trim()}, ');
  }
  out.write(scene.trim());
  if (mood != null && mood.trim().isNotEmpty) {
    out.write(', ${mood.trim()}');
  }
  out.write(', ${frame.clause}, $kArtStyle');
  return out.toString();
}

/// Prompt for a character portrait used by the cast list and message avatars.
String buildCharacterPrompt({
  required String name,
  required String role,
  String? appearance,
  String? mood,
}) {
  final StringBuffer subject = StringBuffer();
  subject.write('$name, $role');
  if (appearance != null && appearance.trim().isNotEmpty) {
    subject.write(', ${appearance.trim()}');
  }
  if (mood != null && mood.trim().isNotEmpty) {
    subject.write(', ${mood.trim()}');
  }
  return '${subject.toString()}, ${ArtFrame.portrait.clause}, $kArtStyle';
}

/// Prompt for a world or story cover.
String buildCoverPrompt({
  required String title,
  required String premise,
  ArtFrame frame = ArtFrame.banner,
  String? setting,
}) {
  final StringBuffer out = StringBuffer();
  out.write('book cover key art for a story titled after the image content; '
      'do not draw any letters');
  out.write(', scene: $premise');
  if (setting != null && setting.trim().isNotEmpty) {
    out.write(', world: ${setting.trim()}');
  }
  out.write(', ${frame.clause}, $kArtStyle');
  return out.toString();
}
