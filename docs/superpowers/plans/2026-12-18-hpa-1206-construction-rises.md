# HPA-1206 — Construction rises as it is built: Implementation plan

[Linear issue](https://linear.app/cwchanap/issue/HPA-1206/construction-rises-as-it-is-built) · [Design spec](../specs/2026-12-18-hpa-1206-construction-rises-design.md)

Single-PR scope on branch `jack65786656/hpa-1206-construction-rises-as-it-is-built`. Checkpoints A–D are green increments inside this one PR, not separate PRs. No changes under `crates/grus-sim/`.

## 0. Baseline and call-site audit

- [ ] Verify clean DVC asset state (`dvc status --json`), record the PR base commit SHA (`<base-sha>` = `60813a7f5018b4cd33eea3414fef1490a0bcf3a9`), and verify pinned Rust and Godot toolchain versions.
- [ ] Audit every caller of `set_state(` and `building_model_error(` across `crates/` and `godot/scripts/` so no stale 2-argument call site remains after switching to the 4-argument `set_state(complete, cold, progress, actively_building)` contract.
- [ ] Fetch and inspect `construction_rising.png` from Linear issue `HPA-1206` as the visual parity reference for Checkpoints B and D.

## A. Rust bridge value-gated progress and active-builder push

- [ ] In `crates/grus-godot/src/lib.rs`, extract `fn construction_progress(construction: &ConstructionState, build_seconds: u32) -> f32` from `building_snapshot` and reuse it in both `building_snapshot` and view-state derivation.
- [ ] Add `const CONSTRUCTION_PROGRESS_STEPS: u8 = 20;` and extend `BuildingLastViewState` to `{ complete: bool, cold: bool, progress_step: u8, building: bool }`.
- [ ] Add pure `fn building_view_state(world: &mut World, entity: Entity) -> Option<BuildingLastViewState>` next to `worker_view_state`:
  - Computes `progress_step = if complete { CONSTRUCTION_PROGRESS_STEPS } else { ((ratio * f32::from(CONSTRUCTION_PROGRESS_STEPS)) as u8).min(CONSTRUCTION_PROGRESS_STEPS - 1) }`.
  - Computes `building = gameplay_active(world) && snapshot_builder_counts(world, team, id, complete).1 > 0` (reusing the HUD's working-builder rule and Team-1 / complete O(1) short-circuit).
- [ ] Update `update_building_view_states` to collect `(Entity, GodotNodeHandle, Option<BuildingLastViewState>)`, evaluate `building_view_state(world, entity)`, and call `set_view_state(handle, state.complete, state.cold, progress_ratio, state.building)` only when `last_state != Some(state)`.
- [ ] Update `BuildingView.set_state` in `godot/scripts/building_view.gd` and every direct `set_state(...)` call in `godot/scripts/smoke_test.gd` to the 4-argument signature so the workspace builds and stays green at this checkpoint.
- [ ] Add pure Rust unit tests in `crates/grus-godot/src/lib.rs` against `construction_progress` and `building_view_state` covering:
  - 0%, intermediate ratios, upper clamp at `19` (`0.95`) while incomplete (even when `progress_seconds >= build_seconds` with `complete == false`), `build_seconds == 0`, and exact `20` (`1.0`) on completion.
  - Value-gate equality: two distinct `progress_seconds` values inside the same 5% band produce equal `BuildingLastViewState` values; crossing a 5% band produces a new state.
  - Active-builder derivation: `Constructing` sets `building = true` while `Playing`, `ToConstruction` / `Idle` keep `building = false`, and `Start` / `Paused` / `Result` force `building = false` (foreign-team and complete gating already covered by `enemy_snapshot_builder_census_is_suppressed`).
- [ ] Verify Checkpoint A end-to-end across the bridge boundary:
  - `git diff --exit-code <base-sha>...HEAD -- crates/grus-sim/` and `git diff --exit-code HEAD -- crates/grus-sim/` both exit `0`.
  - `cargo fmt --all -- --check`, `cargo clippy --workspace --all-targets --locked -- -D warnings`, `cargo clippy -p grus-godot --all-targets --features e2e --locked -- -D warnings`, `cargo test --workspace --locked`, and `cargo test -p grus-godot --lib --features e2e --locked -- --test-threads=1` all pass.
  - Rebuild `cargo build -p grus-godot --locked`, copy the fresh library into `godot/bin/` (re-signing on macOS if applicable), run `godot --headless --path godot --import`, and run `reset_test.tscn` + `smoke_test.tscn` to confirm the live dynamic 4-argument `set_state(...)` call succeeds before starting Checkpoint B.

## B. Unified bottom-anchored layout, rising `Sprite3D`, site fade-out, region-aware picking, and early render check

- [ ] In `godot/scripts/building_view.gd`, extend `opaque_top_pixels`'s existing file-backed `BitMap` scan/cache to also cache each texture's bottom opaque row (`opaque_vertical_span(texture) -> Vector2i`, keeping anonymous runtime `ImageTexture`s uncached).
- [ ] Switch `_apply_painted_sprite_layout` to the single bottom-anchored layout for every painted sprite (`centered = false`, `offset = Vector2(-0.5 * tex_w, 0.0)`, `pixel_size = width / float(tex_w)`, `rotation_degrees = Vector3(-pitch_deg, 0.0, 0.0)`, `position = Vector3(0.0, GROUND_LIFT, 0.5 * depth)`).
- [ ] Update `sprite_pixel_from_local(sprite, local)` and `sprite_local_from_pixel(sprite, pixel)` to handle `Sprite3D.region_enabled` + `region_rect.position` cleanly alongside existing `flip_h` support.
- [ ] Update `_attach_model()` and `_apply_construction_progress()` in `godot/scripts/building_view.gd`:
  - While `!_complete` on the 8 painted kinds: attach `Model` with `SiteSprite` (`construction_site.png`, index 0, `render_priority = 0`) and `RiseSprite` (`<kind>.png`, shared bottom-anchored layout plus `+basis.z * 0.005` nudge, `render_priority = 1`, `region_enabled = true`, `visible = _progress > 0.0`, `cast_shadow = OFF`, `shaded = false`, `billboard = BILLBOARD_DISABLED`, `alpha_cut = ALPHA_CUT_OPAQUE_PREPASS`).
  - On progress updates while `!_complete`: update `RiseSprite.visible` and `RiseSprite.region_rect` in place across `[top_row, bottom_row]` without recreating `Model`, and re-seat `HealthBar` (no `_cached_art_bounds` invalidation needed since `_view_art_bounds` never caches sprite bounds).
  - On live `false -> true` completion for painted kinds: spawn a transient sibling `FadingSite` node outside `Model` (`-basis.z * 0.005`, `render_priority = -1`), swap `Model` once to the single finished unclipped `Sprite3D`, and fade `FadingSite` `modulate:a` to `0.0` over `0.35 s` via `create_tween().set_ignore_time_scale(true)` then `queue_free()`. Keep `set_process(false)` so `is_processing()` remains `false`.
  - On seeded/early-complete attach (`complete == true` before first attach): attach only the finished `Model` with no `FadingSite`.
  - On Wall and Gate: keep existing single `SiteSprite` while incomplete and swap to `wall.glb` / `gate.glb` on completion with no `RiseSprite` and no `FadingSite`.
- [ ] Update `_notification(NOTIFICATION_TRANSFORM_CHANGED)` in `building_view.gd` to run the single bottom-anchored relayout across all `Sprite3D` children under `Model` (reapplying `RiseSprite`'s nudge and region clip).
- [ ] Update `_seat_health_bar()` in `building_view.gd` to take the highest visible top across rendered `Model` `Sprite3D`s — using `opaque_top_pixels(sprite.texture)` for unclipped sprites and `(finished_top.x, maxf(float(cut_y), finished_top.y))` for a visible clipped `RiseSprite` — while keeping the existing `view_local.y + 0.15` offset in Checkpoint B so the existing Lance probe stays green until Checkpoint C adds `BuildProgressBar`.
- [ ] Update `SmokeHelpers.building_model_error` in `godot/scripts/smoke_helpers.gd`:
  - Unfinished painted kinds: verify `SiteSprite` (`construction_site.png`) plus `RiseSprite` (`painted/<kind>.png`, unshadowed/unshaded/non-billboard, no visible meshes).
  - Unfinished Wall/Gate: verify single `SiteSprite` (`construction_site.png`).
  - Completed painted kinds: verify single finished `Sprite3D` (`painted/<kind>.png`, `region_enabled == false`, unshadowed/unshaded/non-billboard, no `SiteSprite` left under `Model`).
  - Completed Wall/Gate: preserve existing `.glb` + rendered mesh check.
- [ ] Extend the standalone Depot mask-difference swap probe in `godot/scripts/smoke_test.gd` to isolate the mid-build reveal:
  - Pick a **Depot-opaque, site-transparent** texel whose row lies between two mid-build progress cuts (e.g., between `0.35` and `0.65`), and project it to a single screen point.
  - At the lower cut (before the reveal crosses that row), assert `Model` is unchanged and `_building_hit_at` returns **no finite-depth hit** (`view == null` or `is_inf(depth)`), confirming neither `SiteSprite` nor the clipped upper portion of `RiseSprite` picks it.
  - Advance progress past that row (still `!complete`), assert `Model` is still the **same node** (in-place growth, no rebuild) with strictly larger `RiseSprite.region_rect.size.y`, and assert `_building_hit_at` at the **exact same screen point** now returns the Depot view with **finite depth (`depth < INF`)**.
  - Keep a transparent-in-both-layers miss check (unmasked `generate_triangle_mesh().intersect_ray(...)` hits while `_model_ray_hit_depth < 0.0` and `_building_hit_at` returns no finite hit).
  - On `set_state(true, ...)`, assert `Model` swaps once to unclipped `depot.png`, `FadingSite` spawns and frees cleanly after its fade, and `is_processing()` stays `false`. Assert Wall and Gate keep their site-sprite-to-GLB swap (no `RiseSprite`).
- [ ] **Early render risk check:** Run all seven headless Godot smokes, then take one windowed 1280×720 capture of a staged rising view (`GRUS_CAPTURE_DIR`) under `gl_compatibility` and inspect it via MCP to confirm clean `RiseSprite`-over-`SiteSprite` layering (no z-fighting or alpha-pass bleed) before starting Checkpoint C.

## C. In-world `BuildProgressBar`, `BuildDust`, camera-up bar seating, live checks, and staged captures

- [ ] In `godot/scenes/building_view.tscn`, add sibling nodes outside `Model`:
  - `BuildProgressBar` (`Node3D` extending `HealthBar`'s `BoxMesh` and unshaded material into `Back` and `Fill` meshes, `cast_shadow = OFF`, `visible = false`).
  - `BuildDust` (`CPUParticles3D` using a procedural `SphereMesh` with an unshaded transparent material, `cast_shadow = OFF`, `emitting = false`, `emission_shape = EMISSION_SHAPE_BOX`, `emission_box_extents = Vector3(0.45, 0.06, 0.45)`).
- [ ] Wire `BuildProgressBar` visibility (`not _complete`), left-to-right fill ratio (`clampf(_progress, 0.0, 1.0)`), and `BuildDust.emitting = (not _complete) and _actively_building` in `godot/scripts/building_view.gd`.
- [ ] Update `_seat_health_bar()` in `godot/scripts/building_view.gd` to seat both bars along **camera-up** while `!_complete`:
  - Compute each bar's projected half-height along `up_world = Vector3(0, cos(pitch), -sin(pitch))` from its live world-space mesh half-extents (`hy * cos(pitch) + hz_world * sin(pitch)`, accounting for `BuildingView`'s root Z footprint scale).
  - Seat `BuildProgressBar` above the highest visible art top by `progress_half_up + BAR_ART_GAP` along `up_world`, and seat `HealthBar` above `BuildProgressBar` by `progress_half_up + health_half_up + BAR_STACK_GAP` along `up_world`, converting each displacement back into `BuildingView`-local coordinates via `global_transform.affine_inverse().basis`.
  - Keep completed `HealthBar` seating at `Vector3(view_local.x, view_local.y + 0.15, view_local.z)` with `BuildProgressBar` hidden.
- [ ] Update `godot/scripts/smoke_test.gd`:
  - Update the unfinished Lance-probe `HealthBar` seat assertion to match the camera-up bar stack above `BuildProgressBar`, while keeping the finished Lance `top.y + 0.15` check unchanged.
  - Add staged damaged-site (`set_health_ratio(0.45)`) probes for both a **2×2** (`Bunkhouse` / `Depot`) and **3×3** (`Barracks`) footprint at mid-build progress: project the live world-space AABB corners of `BuildProgressBar` and `HealthBar` through the active camera and assert their screen-space rectangles are **disjoint** and both sit strictly above the projected art top.
  - Assert `BuildProgressBar` visibility/fill across `0.0`, mid-build, and `1.0`, and `BuildDust.emitting` toggling with `actively_building` and clearing on completion.
  - Add an opt-in (`SmokeHelpers.capture_enabled()`, zero headless overhead) staged capture probe in the main scene (following the `lance-in-world-probe` pattern) that frames a **2×2 `Bunkhouse`** and **3×3 `Barracks`** at deterministic stages and saves 1280×720 PNGs via `SmokeHelpers.capture_frame`:
    - `0.0` (`set_state(false, false, 0.0, false)`),
    - `0.35` (`set_state(false, false, 0.35, true)`, yielding a few rendered frames so `BuildDust` emits visible puffs),
    - `0.65` (`set_state(false, false, 0.65, true)`, yielding a few rendered frames for `BuildDust`),
    - `1.0` (a fresh view attached already complete via `set_state(true, false, 1.0, false)` — no fade wait needed).
- [ ] Update `godot/scripts/economy_smoke_test.gd` (live behavior assertions only — no capture-only timing changes):
  - Reuse the existing four-worker construction + Pause/Resume leg in `_run_construction_journey` to assert that a live unfinished 2×2 `Bunkhouse` advances its `RiseSprite` clip, shows and fills `BuildProgressBar`, emits `BuildDust` while workers construct, stops `BuildDust` on `Paused`, resumes `BuildDust` on `Resume`, keeps mid-build click picking valid, and cleans up on completion and Restart.
- [ ] Verify all seven headless Godot smokes pass at Checkpoint C.

## D. End-to-end acceptance (MCP — automated, no human gate)

- [ ] **No sim diff & Rust gates:** Confirm both `git diff --exit-code <base-sha>...HEAD -- crates/grus-sim/` and `git diff --exit-code HEAD -- crates/grus-sim/` exit `0`, and run:
  - `cargo fmt --all -- --check`
  - `cargo clippy --workspace --all-targets --locked -- -D warnings`
  - `cargo clippy -p grus-godot --all-targets --features e2e --locked -- -D warnings`
  - `cargo test --workspace --locked`
  - `cargo test -p grus-godot --lib --features e2e --locked -- --test-threads=1`
- [ ] **All seven headless Godot smokes:** Stage the built GDExtension, run `godot --headless --path godot --import`, and run all seven scenes requiring exit `0` and each scene's own exact `*_OK` marker; require `SMOKE_STRUCTURE_AUDIT source_bytes=editor` only for `smoke_test.tscn`:
  - `smoke_test.tscn`, `reset_test.tscn`, `economy_smoke_test.tscn`, `combat_lifecycle_smoke_test.tscn`, `wave_smoke_test.tscn`, `defenses_smoke_test.tscn`, `underground_smoke_test.tscn`.
- [ ] **Exported-build E2E & hosted CI (single Linux x86_64 platform):** Verify via GitHub MCP that hosted CI on the final PR head is green across `rust-build-lint`, `unit-tests`, `survival-balance`, and `e2e` (including all seven smokes, exported smoke, and `e2e_boot` with `GRUS_E2E_BINARY` pointing to the real exported binary).
- [ ] **Real 1280×720 staged captures & MCP visual parity against `construction_rising.png`:**
  - Execute windowed `smoke_test.tscn` at 1280×720 with `GRUS_CAPTURE_DIR` set to collect all eight deterministic staged stills (`0.0`, `0.35`, `0.65`, and `1.0` for the 2×2 `Bunkhouse` and 3×3 `Barracks`).
  - Inspect all eight captures via MCP against `construction_rising.png` from `HPA-1206` and verify:
    - 0% shows the construction-site sprite and empty progress bar with no finished facade.
    - ~35% and ~65% reveal the finished painted building bottom-up over the site sprite with visible dust puffs, readable unclipped progress bar, no z-fighting, and properly seated bars.
    - 100% shows the finished painted building with no construction site, progress bar hidden, and dust stopped.
- [ ] Update `README.md` (HPA-697/HPA-1206 presentation note) if needed and record all verification commands, outputs, CI run links, and visual-parity results in this PR description.
