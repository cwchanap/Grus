# Fonts

Barlow draws Latin text. Noto Sans JP and TC are its fallbacks for Japanese and
Traditional Chinese (static TTF files from the npm packages
`@expo-google-fonts/noto-sans-jp` and `-tc` 0.4.4, OFL 1.1).

The Noto files are edited: their vertical metrics are set to Barlow's
(ascender 1000, descender -200 per 1000 units). Godot sizes every line by the
tallest font in the fallback chain, so the original metrics would make every
label taller, English included. Apply the same edit when updating a font
(`pip install fonttools`):

```python
from fontTools.ttLib import TTFont

font = TTFont(path, recalcTimestamp=False)
hhea, os2 = font["hhea"], font["OS/2"]
hhea.ascent, hhea.descent, hhea.lineGap = 1000, -200, 0
os2.sTypoAscender, os2.sTypoDescender, os2.sTypoLineGap = 1000, -200, 0
os2.version = max(os2.version, 4)
os2.fsSelection |= 1 << 7  # USE_TYPO_METRICS
font.save(path)
```

Each Noto `.import` also sets `language_support` to its own language only, so
Japanese and Chinese each get their own character shapes.
