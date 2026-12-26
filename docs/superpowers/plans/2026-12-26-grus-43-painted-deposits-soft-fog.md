# GRUS-43 — Painted deposits and softer fog implementation plan

[Plane ticket GRUS-43](https://app.plane.so/cwchanap/browse/GRUS-43/) · [Design](../specs/2026-12-26-grus-43-painted-deposits-soft-fog-design.md)

One draft PR, with one commit per section. A and B don't depend on each other. Run `dvc pull` first, because both need the painted assets for the Godot checks.

## A. Painted deposits (`godot/`)

- [ ] Show the painted sprite in `resource_view.gd` through the shared painted layout, 1.5 wide on a depth of 1, with the same sprite settings as ruins.
- [ ] Delete the three block models (`.dvc` pointers, `.import` files and ignore entries), `winter_glb_import.gd` with its `.uid` file, and `scripts/build_winter_assets.py`. Keep `snow_albedo.png`. Leave the DVC remote alone, because older commits need the files.
- [ ] Update the main smoke:
  - each deposit shows the right picture for its kind, passes the existing painted import check and sprite settings check (make `SmokeHelpers._sprite_art_error` public and reuse it), and matches the shared layout. This replaces the check that art stays inside its cell;
  - the gather leg at the closest zoom uses the controller's `_view_art_bounds`, which already measures sprites, so it still clicks near the corner of each picture. Delete the smoke's own `_art_bounds`, which then has no callers;
  - a left-click on a worker standing beside a deposit selects that worker.

## B. Softer fog (`grus-godot`, `godot/`)

- [ ] Replace the two transform arrays in the visibility payload with `fog_darkness`, as the spec's contract table pins it. Remove the fog height from Rust.
- [ ] Unit test the payload on small maps: a hidden cell has no corner lighter than itself, a clear cell away from fog is fully clear, the darkest neighbour wins where all three states meet, and corners on the map edge use only cells inside the map.
- [ ] Draw the fog as one plane with the shader and a texture that updates on a new revision. Follow the contract table, and check the size of `fog_darkness` before using it. Keep the snapshot check, the background colour handling, the case without visibility state, and `_revision`, `unexplored_color()` and `EXPLORED_ALPHA`, which the smokes read.
- [ ] Rewrite the shared fog check in `smoke_helpers.gd`, which the main and reset smokes use. It checks the plane's size, position and direction, shadows off, `render_priority` 0, and the texture's format and size. It then compares the texture's bytes with corners worked out from the snapshot's cell states and `EXPLORED_ALPHA`. The old physics interpolation check goes, because nothing moves any more.

## C. Docs

- [ ] `README.md`: the terrain art, fog of war and verification sections. Leave the historical benchmark entries as they are.
- [ ] `godot/assets/winter/README.md`: snow texture only. `godot/assets/resources/README.md`: the pictures are now in the game. `godot/assets/structures/README.md`: drop the line about winter resource models.

## E2E acceptance criteria (MCP)

An agent runs every check with its shell, browser and image tools, on Linux only, because nothing here is platform-specific. Screenshots go on the PR or the ticket, not into Git.

- [ ] **Code checks.** Every lint and test command in `CLAUDE.md` passes: format, both clippy runs, `cargo test --workspace --locked`, the serialized `e2e` library tests and the 90% coverage gate.
- [ ] **Game flow.** All eight headless Godot smokes listed in `CLAUDE.md` pass, including the new checks above. The economy smoke still covers a deposit that is used up and disappears.
- [ ] **Matches the mockup.** In a throwaway scene that is not committed, capture the mockup's three views at 1920×1080: normal zoom with workers gathering, the city's north-west corner, and fully zoomed out. Compare each with `grus-43-mockup.jpg` for picture, size, placement and fade.
- [ ] **Fog edge.** In those captures, brightness across a straight edge changes gradually over about one cell, with no jump at a cell border. Fully unknown ground has exactly the background colour.
- [ ] **Hidden ground.** Compare the same paused frame with the old and the new fog, leaving out the deposits themselves. No pixel inside an explored or unknown cell is lighter than before, apart from rounding.
- [ ] **Markers on fogged ground.** Capture a building placement preview and its range ring on explored ground, before and after. Both stay as visible as they are today, and the smoke's existing check that they draw above the fog still passes.
- [ ] **Deposits by eye.** From the captures alone, name the kind of every visible deposit by shape at the normal zoom and by colour fully zoomed out, then compare with the bridge's kinds. All match.
- [ ] **Benchmark.** The 200 unit benchmark passes in CI. Run it locally before and after on the same machine, and put both mean frame times on the PR.
- [ ] **No leftovers.** A search finds no reference to the deleted models, import script or build script outside `docs/`.
