# GRUS-43 — Painted deposits and softer fog implementation plan

[Plane ticket GRUS-43](https://app.plane.so/cwchanap/browse/GRUS-43/) · [Design](../specs/2026-12-26-grus-43-painted-deposits-soft-fog-design.md)

One draft PR, with one commit per section. A and B don't depend on each other. Run `dvc pull` first, because both need the painted assets for the Godot checks.

## A. Painted deposits (`godot/`)

- [ ] Show the painted sprite in `resource_view.gd` through the shared painted layout, 1.5 wide on a depth of 1, with the same sprite settings as ruins.
- [ ] Delete the three block models (`.dvc` pointers, `.import` files and ignore entries), `winter_glb_import.gd` and `scripts/build_winter_assets.py`. Keep `snow_albedo.png`. Leave the DVC remote alone, because older commits need the files.
- [ ] Update the main smoke:
  - each deposit shows the right picture for its kind, passes the existing painted import check, and matches the shared layout. This replaces the check that art stays inside its cell;
  - the gather leg at the closest zoom measures sprites as well as meshes, so it still clicks near the corner of each picture;
  - a left-click on a worker standing beside a deposit selects that worker.

## B. Softer fog (`grus-godot`, `godot/`)

- [ ] Replace the two transform arrays in the visibility payload with the corner darkness bytes. Remove the fog height from Rust.
- [ ] Unit test the payload on small maps: a hidden cell has no corner lighter than itself, a clear cell away from fog is fully clear, the darkest neighbour wins where all three states meet, and corners on the map edge use only cells inside the map.
- [ ] Draw the fog as one plane with the shader and a texture that updates on a new revision. Keep the snapshot check, the background colour handling and the case without visibility state.
- [ ] Rewrite the shared fog check in `smoke_helpers.gd`, which the main and reset smokes use. It compares the uploaded texture with corners worked out from the snapshot's cell states, and checks that the plane covers the map exactly.

## C. Docs

- [ ] `README.md`: the terrain art, fog of war and verification sections. Leave the historical benchmark entries as they are.
- [ ] `godot/assets/winter/README.md`: snow texture only. `godot/assets/resources/README.md`: the pictures are now in the game.

## E2E acceptance criteria (MCP)

An agent runs every check with its shell, browser and image tools, on Linux only, because nothing here is platform-specific. Screenshots go on the PR or the ticket, not into Git.

- [ ] **Code checks.** Every lint and test command in `CLAUDE.md` passes: format, both clippy runs, `cargo test --workspace --locked`, the serialized `e2e` library tests and the 90% coverage gate.
- [ ] **Game flow.** All eight headless Godot smokes listed in `CLAUDE.md` pass, including the new checks above. The economy smoke still covers a deposit that is used up and disappears.
- [ ] **Matches the mockup.** In a throwaway scene that is not committed, capture the mockup's three views at 1920×1080: normal zoom with workers gathering, the city's north-west corner, and fully zoomed out. Compare each with `grus-43-mockup.jpg` for picture, size, placement and fade.
- [ ] **Fog edge.** In those captures, brightness across a straight edge changes gradually over about one cell, with no jump at a cell border. Fully unknown ground has exactly the background colour.
- [ ] **Hidden ground.** Compare the same paused frame with the old and the new fog, leaving out the deposits themselves. No pixel inside an explored or unknown cell is lighter than before, apart from rounding.
- [ ] **Markers on fogged ground.** Capture a building placement preview and its range ring on explored ground, before and after. Both stay as visible as they are today.
- [ ] **Deposits by eye.** From the captures alone, name the kind of every visible deposit by shape at the normal zoom and by colour fully zoomed out, then compare with the bridge's kinds. All match.
- [ ] **Benchmark.** The 200 unit benchmark passes in CI. Run it locally before and after on the same machine, and put both mean frame times on the PR.
- [ ] **No leftovers.** A search finds no reference to the deleted models, import script or build script outside `docs/`.
