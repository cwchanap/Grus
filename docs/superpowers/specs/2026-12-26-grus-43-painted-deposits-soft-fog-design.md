# GRUS-43 — Painted deposits and softer fog design

[Plane ticket GRUS-43: Painted deposits and softer fog in game](https://app.plane.so/cwchanap/browse/GRUS-43/) · [Implementation plan](../plans/2026-12-26-grus-43-painted-deposits-soft-fog.md)

## Goal and scope

Two parts of the map still look unlike the painted game around them. One PR fixes both.

| # | Problem today | After this PR |
| --- | --- | --- |
| 1 | The 30 deposits are small block models. | They show the painted Food, Scrap and Coal pictures from GRUS-42. |
| 2 | Fog ends in square steps. | Each fog edge fades over about one cell. |

The target look is `grus-43-mockup.jpg` on the ticket (HTML in the `.zip` next to it). It was captured on 2026-12-26 from a throwaway version of this design running in the real game.

**Non-goals**

- Vision rules, deposit positions, amounts and gathering.
- The minimap, which keeps one flat pixel per cell.
- Dimming buildings, ruins or deposits that stand on explored ground. They stay at full brightness, as today.
- The hard line where the map itself ends.
- New art, animated fog, a fog setting, or a fallback to the old models.

## Architecture

`grus-sim` does not change. `grus-godot` changes one snapshot payload, and the rest is in `godot/`.

### 1. Painted deposits (`resource_view.gd`)

- The view shows one painted sprite, picked by the resource kind it already receives. It uses the shared layout that ruins and buildings use (`BuildingView.layout_painted_sprite`), with a width of 1.5 and a depth of 1. The picture is centred on its cell, with its bottom edge on the cell's camera side.
- The bridge still owns the view's position, when it shows and when it is removed, so fog reveal and used-up deposits work as they do now.
- A right-click gathers on an opaque pixel of the picture or inside the existing radius around the deposit's centre. It uses the same opaque-pixel test as building clicks. Selecting a worker never looks at deposits.
- The grey placeholder for an unknown kind goes away. There are three kinds and all have art, so an unknown kind is an error.
- The three block models, their import script and `scripts/build_winter_assets.py` are deleted. `snow_albedo.png` stays where it is.

### 2. Softer fog (`grus-godot` payload, `fog_of_war.gd`)

Today Rust sends one tile transform for every fogged cell, and Godot draws two layers of square tiles. Both layers are replaced by one map-sized plane with a small shader that reads a darkness texture.

- **Darkness at cell corners.** The texture has one value for each grid corner, so it is 257×193 for the 256×192 map. A corner takes the darkest of the cells that touch it, inside the map only. The values are clear, explored (45% dark, as today) and unknown (fully dark). They are stored as opacity, not as states 0 to 2, so that blending between them is correct.
- **Why this keeps hidden ground hidden.** All four corners of a hidden cell are at least as dark as the cell, so blending between them never lightens it. A clear cell next to it goes from dark at the shared border to clear at its far side. The fade is therefore one cell wide and always on the clearer side.
- **Where it is computed.** In Rust, in the same pass that already builds the minimap bytes. The two transform arrays leave `visibility_snapshot()`, and `fog_darkness` replaces them (contract below). When the visibility revision changes, Godot checks its size, writes it into one kept `Image` and updates one kept texture from it, as the minimap does.
- **Who owns the 45%.** `EXPLORED_ALPHA` stays on `fog_of_war.gd` as the documented value, and Rust mirrors it, as it already does for the minimap colours. The smoke works out the expected byte from `EXPLORED_ALPHA`, so the two can't drift apart. The fog height is no longer needed in Rust.
- **What stays.** The colour, which must still equal the background colour behind the map edge, the plane's height, the check that rejects a mismatched snapshot, and no fog when there is no visibility state.

**Fixed contracts.** Most mistakes here would still compile and look almost right, so they are pinned.

| Item | Contract |
| --- | --- |
| Payload | `fog_darkness: PackedByteArray`, row by row, `(width + 1) × (height + 1)` bytes, each 0 (clear), 115 (explored) or 255 (unknown) |
| Texture | `FORMAT_R8`, no mipmaps, `filter_linear, repeat_disable`. It must not be marked `source_color`, or 45% would be decoded to about 17%. |
| Sampling | `uv = (UV * (tex_size - 1.0) + 0.5) / tex_size`, so each grid corner lands on the middle of its texel. Plain `UV` drifts by up to half a cell towards the map edges and would lighten hidden ground. |
| Colour | The fog colour uniform is `source_color`, so it matches the background |
| Drawing | `unshaded, depth_draw_never, blend_mix, shadows_disabled`, `cast_shadow` off, `render_priority` 0. The placement footprint, ghost and range ring lie below or inside the fog and show through it only because they draw later, at priority 1. |
| Plane | Faces up, `width × height`, centred at `(width / 2, FOG_Y, height / 2)`. It never moves, so it needs no physics interpolation setting. |

## What the trial showed

Measured on 2026-12-26 on main `ab61aa9`, at 1920×1080 with software rendering.

| Question | Result |
| --- | --- |
| Do square steps remain? | None at the normal zoom or fully zoomed out. Diagonal edges keep a slight soft wave. |
| Can the three kinds be told apart? | By shape at the normal zoom, and by colour fully zoomed out: tan, light grey, black. |
| Do clicks on the pictures work? | 4,988 opaque points on the visible deposits, tested at the closest, normal and widest zoom. All found the right deposit. |
| Can workers beside a deposit still be selected? | Yes, all four, at the same three zooms. |
| Does it cost frame time? | No sign of it: 179 ms a frame against 189 ms with the tiles, over 60 frames each. |

A second fade was tried that measures the distance to the nearest darker cell. It kept thin spikes where one cell sticks out of the circle of sight, and its diagonals looked more jagged.

## Key trade-offs

- **The fade costs the player a little clear ground.** Up to one cell at the edge of sight looks dimmer than it is. A clear cell with darker cells at all four corners looks fully dark. Enemies there are still drawn at full brightness, so nothing that matters is lost.
- **A small shader instead of tiles.** It is new code of about ten lines, but it removes the tile layers, their transform payload and the rules that kept them from sliding between cells. The payload shrinks from up to 2.4 MB to 50 KB for each change.
- **Only the visible picture takes clicks.** The picture is 1.5 cells wide, so accepting its whole rectangle took clicks meant for a site or ground behind it. A transparent corner now passes the click on. Visible art that covers the cell behind, such as the top of a Coal pile, still gathers.
