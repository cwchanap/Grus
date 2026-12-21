# Structure art (HPA-291 / HPA-697 / HPA-1105 / HPA-1108)

Every catalogue building kind renders a painted PNG sprite under `painted/`,
including Wall and Gate, which choose directional sheets from the live wall
shape; the shared `painted/construction_site.png` serves every unfinished
building. Lost Gates render `painted/gate_destroyed.png` and ruins cycle the
three `painted/ruin_*.png` props. No structure GLB remains; the remaining
winter resource props live under `assets/winter/`.

Naming contract: `building_view.gd` `painted_texture_path(kind, shape)` maps
other catalogue kinds to `painted/<snake>.png` and Wall/Gate to
`painted/wall_<shape>.png` / `painted/gate_<shape>.png`, where `shape` is
`horizontal`, `vertical` or `corner` (Gate uses horizontal or vertical). The
battlefield controller computes each Wall/Gate shape from its live
neighbours (sites count as neighbours) and swaps textures in place on the
existing sprites. An unfinished building shows the shared site sprite with
the finished art rising bottom-up over it; live completion swaps to the
finished sprite once and fades the site sprite out behind it. Cold is a
reversible `Sprite3D.modulate` tint.

The building sprites are authored art copied from
`art-src/2026-11-09/sprites/`; the wall, gate, lost-Gate and ruin sprites are
HPA-1105 art generated with Codex and processed by
`art-src/2026-12-19/process.py`. All are presentation-only: no physics,
collision, navigation or occluder nodes.

## Painted wall, gate and ruin sprites (HPA-1105)

Nine painted PNGs sit beside the building sprites in `painted/`. All nine are
512×512 RGBA with a transparent background, generated from the Frostline
references and processed by `art-src/2026-12-19/process.py` (sources, prompts
and the `picks.json` of chosen candidates are there).

| File | Shows | Tiling and placement |
| --- | --- | --- |
| `wall_horizontal.png` | One 1×1 Wall in an east–west run | Seamless across left and right edges (512-px period); wall occupies rows 18–505 (488 px tall) |
| `wall_vertical.png` | One 1×1 Wall in a north–south run | Seamless vertically with a **414-px** period (below), band centred |
| `wall_corner.png` | The ring's corner bastion | Symmetric, so one sprite serves all four corners; sits on a wall tile, edges match `wall_horizontal.png` |
| `gate_horizontal.png` | Intact Gate in an east–west wall | Sits on a wall tile, edges match `wall_horizontal.png` |
| `gate_vertical.png` | Intact Gate in a north–south wall | Sits on a wall tile, wall band runs on above and below; one roof lamp (the generated front-porch lamp is cut off) |
| `gate_destroyed.png` | Rubble and a broken frame, a clear breach | Low heap (rows 220–439, about half the wall height), symmetric, usable in either wall direction; it ends just under the 414-px line, so the next wall segment south hides only its last 26 rows in a north–south wall |
| `ruin_collapsed_building.png` | Collapsed building prop | Compact, bottom-centred; laid out at each 4×4 ruin rectangle |
| `ruin_wrecked_vehicle.png` | Snow-covered wrecked truck prop | as above |
| `ruin_frozen_debris.png` | Frozen debris pile prop | as above |

Placement contract, the same as for the building sprites: the quad is one cell wide and square, pitched
to the 54° camera, with its bottom edge on the cell's camera-side edge (`layout_painted_sprite`).
Cells further north therefore sit `sin(54°) × 512 ≈ 414` px higher on screen, which is why
`wall_vertical.png` repeats every 414 px: the 98 px of one sprite that overlap its northern neighbour show
identical pixels, so a straight run has no seam. `gate_vertical.png` keeps its whole gatehouse above that
414-px line so the next wall segment south does not cover it.

Wall height is 488 of 512 px (rows 18–505), as tall as the tile allows while the corner bastion and the
east–west gatehouse still stand a little above it (rows 4–505). On screen a wall tile is as tall as it is
wide (40 px at 1080p, 26.7 px at 720p) but its cell is only `sin(54°)` of that deep (32.4 px at 1080p,
21.6 px at 720p). The sprite's bottom edge is the wall cell's south edge, so the art stands 38.6 px above it
at 1080p (25.7 px at 720p), and a unit is hidden only where its feet are lower than that:

| Unit position | Feet above the sprite bottom | 1080p | 720p |
| --- | --- | --- | --- |
| On the north edge of the cell behind the wall | 1 cell depth | lowest ~6 px hidden | lowest ~4 px hidden |
| Centred in the next cell (where the sim puts units, `Map::cell_center`) | 1.5 cell depths (48.6 px at 1080p) | clears the wall by ~10 px: nothing hidden | clears it by ~7 px: nothing hidden |

A 512-px tile cannot do more. Stretching the Wall quad taller would break the 414 px vertical seam.
`process.py mockup` renders both positions with guide lines
(`contact_sheets/units_behind_wall_4x.png`).
