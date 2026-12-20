# Aster RP — Brand Art Notes

## Art direction (one bible for every image)
1927, a fog-bound southern Chinese treaty port: night rain, stone quays, iron mooring bollards, brick godowns, wooden sampans and a rusted freighter, cast-iron gas lamps with warm halos. Oil-paint / heavy impasto brushwork, cinematic volumetric fog, visible film grain and a restrained palette of deep teal shadows, ochre amber light and a small oxblood-red accent. Faces must read as real East Asian people, never cartoon or anime. **No lettering of any kind may appear inside the frame** — the model happily invents fake glyphs, so every negative prompt bans text, letters, kanji, numbers, watermarks, signatures and logos.

## Delivered images
- `world_fog_harbor.webp` (768×432, banner) — World cover. Wide panorama: quay with bollards and brick godowns, boats in the mist, two lamps burning amber, a lone raincoated figure with a lantern from behind. Leaves the lower-left area calm enough for overlaid UI text.
- `story_third_rainy_night.webp` (768×1024, portrait) — Story cover for "The Third Rainy Night". Empty wet pier, one lamp, a woman with a red umbrella in a dark qipao from behind, wet plank reflections, fog swallowing the far shore. Rendered 1024² and centre-cropped to portrait.
- `char_linhe.png` (832×832) — Character portrait of detective Lin He: gaunt East Asian face, tired but sharp eyes, stubble, dark fedora and wool overcoat, harbour lights bokeh behind. Known blemish: glossy bead-like highlights down the coat front.
- `char_ayuan.webp` (832×832) — Character portrait of A Yuan: bob cut, dark crossed-collar jacket, stubborn gaze, both hands holding a bamboo-framed paper kite under a rainswept eave.

## Not generated (stopped on request)
`persona_shenmo.png`, `ambience_dock_rain.png`, `keyvisual_aster.png`, `emblem_aster.png`. The app should fall back to its built-in placeholder for those roles (gradient panel / initial-letter avatar) until art is supplied. A usable emblem candidate was rendered but not filed into `assets/brand/` (teal + ochre geometric aster), if the team decides to adopt it later.

## Honest limitations
Single-shot text-to-image from one base model (Anima) — no character LoRA, no seed-locked identity, no expression or multi-view sheets. So: framing and palette are consistent, identity is not; the two portraits will not reliably match if regenerated at another seed, and the same character in a future illustration may look like a close relative rather than the same person. Backgrounds carry generic harbour dressing rather than story-specific set design. Crops were done in post from the rendered frames, so edges may be slightly softer than the centres.
