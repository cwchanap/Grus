# Painted resource deposit art (GRUS-42)

Three painted 512×512 RGBA PNG sprites under `painted/` for Food, Scrap and Coal
deposits on the surface map. All three PNGs are tracked by DVC (`.png.dvc` files
committed here; binaries ignored via `painted/.gitignore`); this README and the
`.png.import` files are tracked in Git.

These pictures are now in the game: `resource_view.gd` shows each deposit's
painted sprite for its resource kind through the shared
`BuildingView.layout_painted_sprite` layout (1.5 wide over a depth of 1).

| File | Subject | Main colour | Canvas bounds (`512×512`) |
| --- | --- | --- | --- |
| `painted/food.png` | Snow-covered ration cache: stacked wooden crates, open top crate with burlap grain sacks, tin cans, biscuit and sausage, red tarp | Warm tan and red | `488×409`, centred (`cx=255.5`), bottom pad `10` px |
| `painted/scrap.png` | Salvage metal heap: riveted steel plates, prominent front gear, flanged pipes, I-beam, bolts and nuts with frost | Light grey steel (minimal rust) | `488×453`, centred (`cx=255.5`), bottom pad `10` px |
| `painted/coal.png` | Faceted coal seam boulders with snow dusted along upper ledges | Black with cool blue highlights | `488×436`, centred (`cx=255.5`), bottom pad `10` px |

## Format and import settings

- 512×512 straight RGBA PNG, transparent background (`alpha = 0`), single compact
  object bottom-centred with 10 px bottom margin to match `structures/painted/ruin_*.png`.
- No text, no ground plate, no cast shadow, no people.
- RGB is dilated 6 px into transparent border pixels so mipmap downsampling stays
  clean on both snow and dark fog (`#05080d`).
- Import settings match `structures/painted/depot.png.import` and
  `ruin_frozen_debris.png.import` (`compress/mode=0` lossless, `mipmaps/generate=true`).

## Readability

Checked on `assets/winter/snow_albedo.png`, explored snow (45% `#05080d` fog
overlay), and unexplored dark fog (`#05080d`):

- **90 px (closest zoom) and 60 px (normal zoom):** told apart by both shape and
  colour (tan/red crate stack, light-grey steel gear/plates mound, dark faceted
  coal boulders with blue sheen).
- **14 px (fully zoomed out):** told apart by colour alone (warm tan/red vs.
  cool light grey vs. jet black/blue).
- **Edges:** 0 green spill pixels in opaque or anti-aliased edge pixels; clean
  dark contours on snow and `#05080d` dark fog.

## Source and prompts

Generated with built-in image generation (`generate_image`, `1:1`, `1024×1024`
RGB on flat `#00FF00` chroma-green background), conditioned on:

1. `godot/assets/structures/painted/ruin_frozen_debris.png` (style, camera angle, outline weight, snow)
2. `godot/assets/structures/painted/depot.png` (style, camera angle, outline weight, snow)
3. Matching top-bar icon: `godot/assets/ui/icons/resources/{food,scrap,coal}.png` (subject silhouette)

Shared style framing (all three):

> Painted 2.5D RTS game prop sprite in the exact Frostline winter-survival style
> of the first two reference images (ruin_frozen_debris and depot): same soft
> painterly shading, crisp thick dark charcoal outer outline, cool upper-left
> lighting, chunky snow caps with icy blue-grey shadows, and high three-quarter
> orthographic camera angle (tilted ~54 degrees down, looking north).
>
> Composition: Single compact cluster/mound filling ~85% of the canvas width,
> sitting flat at the bottom center. NO ground plate, NO snow patch base under
> it, NO cast shadow, NO text, NO letters, NO numbers, NO people.
>
> Background: Completely flat, uniform, solid pure chroma green #00FF00
> background with sharp, clean dark charcoal outer contour separating the entire
> object cleanly from the solid green background.

Subject prompts:

- **`food.png`:** ONE compact snow-covered ration cache resource deposit,
  echoing the silhouette and contents of the food icon scaled up into a chunky
  world-map cache. Sturdy, chunky pile of warm golden-tan wooden ration crates
  stacked slightly angled, one open crate overflowing with tied beige burlap
  grain sacks, a bold crimson-red tarp and red-painted crate bands/stripe, and
  snow drifted along the top edges (keep snow moderate so warm tan wood and bold
  red accents dominate).
- **`scrap.png`:** ONE compact salvage scrap metal deposit, echoing the
  silhouette and iconic elements of the scrap icon. Bold triangular/mounded heap
  of large light-grey riveted steel plates, one big chunky light-grey
  cogwheel/gear leaning forward on the front-right, thick flanged metal pipes
  and an I-beam sticking out at crisp angles, with chunky frost/snow tucked on
  top ridges. Main colour bright, clean light-grey / silver-blue steel with only
  very minimal tiny flecks of rust in crevices so it is never mistaken for Food.
- **`coal.png`:** ONE compact black coal seam outcrop resource deposit breaking
  upward, closely echoing the bold faceted silhouette of the coal icon. Jagged,
  towering cluster of large, chunky, sharply faceted jet-black coal boulders and
  angled coal chunks thrusting up from the bottom center, with crisp bright
  cool-blue specular highlights catching the faceted ridges and a light dusting
  of packed snow along upper ledges.

## Post-processing

1. On `food`, removed a faint red stencil mark from the lower-left vertical wood
   planks by re-tinting those pixels to match the adjacent clean wood plank
   chromaticity and luminance (leaving the diagonal brace and dark plank seams
   untouched).
2. Removed the `#00FF00` background via green-excess alpha keying with linear
   foreground unmixing on semi-transparent edge pixels and gentle green despill.
3. Cropped to alpha bounds (`alpha > 0.08`), Lanczos-downsampled in
   premultiplied RGBA to `488` px max dimension, centred horizontally, and
   placed `10` px above the bottom edge on a `512×512` transparent canvas.
4. Dilated opaque border RGB 6 px outward into transparent pixels to prevent
   dark/colour halos during mipmap generation.
