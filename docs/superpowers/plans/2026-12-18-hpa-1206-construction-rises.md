# HPA-1206 — Construction rises as it is built: Implementation plan

[Linear issue](https://linear.app/cwchanap/issue/HPA-1206/construction-rises-as-it-is-built) · [Design spec](../specs/2026-12-18-hpa-1206-construction-rises-design.md)

Single-PR scope on branch `jack65786656/hpa-1206-construction-rises-as-it-is-built`. Checkpoints A–D are green increments inside this one PR, not separate PRs. No changes under `crates/grus-sim/`.

## 0. Baseline and call-site audit

- [ ] Verify clean DVC asset state (`dvc status --json`), record the PR base commit SHA (`<base-sha>` = `60813a7f5018b4cd33eea3414fef1490a0bcf3a9`), and verify pinned Rust and Godot toolchain versions.
- [ ] Audit every caller of `set_state(` and `building_model_error(` across `crates/` and `godot/scripts/` so no stale 2-argument call site remains after switching to the 4-argument `set_state(complete, cold, progress, actively_building)` contract.
- [ ] Fetch and inspect `construction_rising.png` from Linear issue `HPA-1206` as the visual parity reference for Checkpoint D.

## A. Rust bridge value-gated progress and active-builder push

- [ ] In `crates/grus-godot/src/lib.rs`, add `const CONSTRUCTION_PROGRESS_STEPS: u8 = 20;` and pure helper `building_progress_step(progress_seconds: f32, build_seconds: u32, complete: bool) -> u8` (returns `20` when complete, `0` when `build_seconds == 0`, otherwise `floor((progress / build_seconds).clamp(0.0, 1.0) * 20.0)` clamped to `0..=19`).
- [ ] Extend `BuildingLastViewState` to `{ complete: bool, cold: bool, progress_step: u8, building: bool }`.
- [ ] In `update_building_view_states`, derive a transient `HashSet<(TeamId, BuildingId)>` of sites with at least one `WorkerTask::Constructing { building, .. }` when `gameplay_active(world)` is true (empty when not `Playing`), compute each building's `BuildingLastViewState`, and call `set_view_state(handle, complete, cold, progress_ratio, actively_building)` only when `last_state != Some(&state)`.
- [ ] Update `BuildingView.set_state` in `godot/scripts/building_view.gd` and every direct `set_state(...)` call in `godot/scripts/smoke_test.gd` to the 4-argument signature so the workspace builds and stays green at this checkpoint.
- [ ] Add Rust unit tests in `crates/grus-godot/src/lib.rs` covering:
  - `building_progress_step` at 0%, intermediate ratios, upper clamp at `19` (`0.95`) while incomplete (even at `progress_seconds >= build_seconds` with `complete == false`), `build_seconds == 0`, and exact `20` (`1.0`) when `complete == true`.
  - Active-builder derivation: `Constructing` sets `building = true` while `Playing`, `ToConstruction` / `Idle` / foreign-team workers keep `building = false`, and `Start` / `Paused` / `Result` force `building = false`.
  - Value-gating: unchanged quantized step and flags produce no redundant state change.
- [ ] Verify Checkpoint A end-to-end across the bridge boundary:
  - `git diff --exit-code <base-sha>...HEAD -- crates/grus-sim/` and `git diff --exit-code HEAD -- crates/grus-sim/` both exit `0`.
  - `cargo fmt --all -- --check`, `cargo clippy --workspace --all-targets --locked -- -D warnings`, `cargo clippy -p grus-godot --all-targets --features e2e --locked -- -D warnings`, `cargo test --workspace --locked`, and `cargo test -p grus-godot --lib --features e2e --locked -- --test-threads=1` all pass.
  - Rebuild `cargo build -p grus-godot --locked`, copy the fresh library into `godot/bin/` (re-signing on macOS if applicable), run `godot --headless --path godot --import`, and run `reset_test.tscn` + `smoke_test.tscn` to confirm the live dynamic 4-argument `set_state(...)` call succeeds before starting Checkpoint B.

## B. Rising `Sprite3D`, site fade-out, region-aware picking, and reveal ray tests

- [ ] In `godot/scripts/building_view.gd`, add file-backed-only caching for each texture's opaque vertical span (`opaque_vertical_span(texture) -> Vector2i`, reusing `alpha_mask(texture)` without caching anonymous runtime `ImageTexture`s).
- [ ] Update `sprite_pixel_from_local(sprite, local)` and `sprite_local_from_pixel(sprite, pixel)` to handle `Sprite3D.region_enabled` + `region_rect.position` cleanly alongside existing `flip_h` support.
- [ ] Update `_attach_model()` and `_apply_construction_progress()` in `godot/scripts/building_view.gd`:
  - While `!_complete` on the 8 painted kinds: attach `Model` with `SiteSprite` (`construction_site.png`, index 0, `render_priority = 0`) and `RiseSprite` (`<kind>.png`, `centered = false`, `offset = Vector2(-0.5 * tex_w, 0.0)`, bottom-anchored at `(0, GROUND_LIFT, 0.5 * depth) + basis.z * 0.005`, `render_priority = 1`, `region_enabled = true`, `visible = _progress > 0.0`, `cast_shadow = OFF`, `shaded = false`, `billboard = BILLBOARD_DISABLED`, `alpha_cut = ALPHA_CUT_OPAQUE_PREPASS`).
  - On progress updates while `!_complete`: update `RiseSprite.visible` and `RiseSprite.region_rect` in place across `[opaque_top_row, opaque_bottom_row]` without recreating `Model`, invalidate `_cached_art_bounds` if present, and re-seat `HealthBar`.
  - On live `false -> true` completion for painted kinds: spawn a transient sibling `FadingSite` node outside `Model` (`-basis.z * 0.005`, `render_priority = -1`), swap `Model` once to the single finished unclipped `Sprite3D`, and fade `FadingSite` `modulate:a` to `0.0` over `0.35 s` via `create_tween().set_ignore_time_scale(true)` then `queue_free()`. Keep `set_process(false)` so `is_processing()` remains `false`.
  - On seeded/early-complete attach (`complete == true` before first attach): attach only the finished `Model` with no `FadingSite`.
  - On Wall and Gate: keep existing single `SiteSprite` while incomplete and swap to `wall.glb` / `gate.glb` on completion with no `RiseSprite` and no `FadingSite`.
- [ ] Update `_notification(NOTIFICATION_TRANSFORM_CHANGED)` in `building_view.gd` to relayout all `Sprite3D` children under `Model` (preserving `RiseSprite`'s bottom anchor, clip rect, and depth nudge).
- [ ] Update `_seat_health_bar()` in `building_view.gd` to compute the highest visible opaque row across rendered `Model` `Sprite3D`s (respecting `RiseSprite`'s active `cut_y`) while keeping the existing `view_local.y + 0.15` offset in Checkpoint B so the existing Lance probe (`top.y + 0.15` on both incomplete and finished states) remains green until Checkpoint C adds `BuildProgressBar`.
- [ ] Update `SmokeHelpers.building_model_error` in `godot/scripts/smoke_helpers.gd`:
  - Unfinished painted kinds: verify `SiteSprite` (`construction_site.png`) plus `RiseSprite` (`painted/<kind>.png`, unshadowed/unshaded/non-billboard, no visible meshes).
  - Unfinished Wall/Gate: verify single `SiteSprite` (`construction_site.png`).
  - Completed painted kinds: verify single finished `Sprite3D` (`painted/<kind>.png`, `region_enabled == false`, unshadowed/unshaded/non-billboard, no `SiteSprite` left under `Model`).
  - Completed Wall/Gate: preserve existing `.glb` + rendered mesh check.
- [ ] Extend the standalone Depot mask-difference swap probe in `godot/scripts/smoke_test.gd` to isolate the mid-build reveal:
  - Pick a **Depot-opaque, site-transparent** texel whose row lies between two mid-build progress cuts (e.g., between `0.33` and `0.66`), and project it to a single screen point.
  - At the lower cut (before the reveal crosses that row), assert `Model` is unchanged and `_building_hit_at` returns **no finite-depth hit** (`view == null` or `is_inf(depth)`), confirming neither `SiteSprite` nor the clipped upper portion of `RiseSprite` picks it.
  - Advance progress past that row (still `!complete`), assert `Model` is still the **same node** (in-place growth, no rebuild) with strictly larger `RiseSprite.region_rect.size.y`, and assert `_building_hit_at` at the **exact same screen point** now returns the Depot view with **finite depth (`depth < INF`)**.
  - Keep a transparent-in-both-layers miss check (unmasked `generate_triangle_mesh().intersect_ray(...)` hits while `_model_ray_hit_depth < 0.0` and `_building_hit_at` returns no finite hit).
  - On `set_state(true, ...)`, assert `Model` swaps once to unclipped `depot.png`, `FadingSite` spawns and frees cleanly after its fade, and `is_processing()` stays `false`. Assert Wall and Gate keep their site-sprite-to-GLB swap (no `RiseSprite`).
- [ ] Verify all seven headless Godot smokes pass at Checkpoint B.

## C. In-world `BuildProgressBar`, `BuildDust`, camera-up bar seating, and captures

- [ ] In `godot/scenes/building_view.tscn`, add sibling nodes outside `Model`:
  - `BuildProgressBar` (`Node3D` with unshaded `Back` and `Fill` `BoxMesh` children, `cast_shadow = OFF`, `visible = false`).
  - `BuildDust` (`CPUParticles3D` using a procedural `SphereMesh` with an unshaded transparent material, `cast_shadow = OFF`, `emitting = false`, `emission_shape = EMISSION_SHAPE_BOX`, `emission_box_extents = Vector3(0.45, 0.06, 0.45)`).
- [ ] Wire `BuildProgressBar` visibility (`not _complete`), left-to-right fill ratio (`clampf(_progress, 0.0, 1.0)`), and `BuildDust.emitting = (not _complete) and _actively_building` in `godot/scripts/building_view.gd`.
- [ ] Update `_seat_health_bar()` in `godot/scripts/building_view.gd` to seat both bars along **camera-up** while `!_complete`:
  - Compute each bar's projected half-height along `up_world = Vector3(0, cos(pitch), -sin(pitch))` from its live world-space mesh half-extents (`hy * cos(pitch) + hz_world * sin(pitch)`, accounting for `BuildingView`'s root Z footprint scale).
  - Seat `BuildProgressBar` above the highest visible opaque art top by `progress_half_up + BAR_ART_GAP` along `up_world`, and seat `HealthBar` above `BuildProgressBar` by `progress_half_up + health_half_up + BAR_STACK_GAP` along `up_world`, converting each displacement back into `BuildingView`-local coordinates via `global_transform.affine_inverse().basis`.
  - Keep completed `HealthBar` seating at `Vector3(view_local.x, view_local.y + 0.15, view_local.z)` with `BuildProgressBar` hidden.
- [ ] Update `godot/scripts/smoke_test.gd`:
  - Update the unfinished Lance-probe `HealthBar` seat assertion to match the camera-up bar stack above `BuildProgressBar`, while keeping the finished Lance `top.y + 0.15` check unchanged.
  - Add staged damaged-site (`set_health_ratio(0.45)`) probes for both a **2×2** (`Depot` / `Bunkhouse`) and **3×3** (`Barracks`) footprint at mid-build progress: project the live world-space AABB corners of `BuildProgressBar` and `HealthBar` through the active camera and assert their screen-space rectangles are **disjoint** and both sit strictly above the projected art top.
  - Assert `BuildProgressBar` visibility/fill across 0%, mid-build, and 100%, and `BuildDust.emitting` toggling with `actively_building` and clearing on completion.
- [ ] Update `godot/scripts/economy_smoke_test.gd`:
  - Reuse the existing four-worker construction + Pause/Resume leg in `_run_construction_journey` to assert that a live unfinished 2×2 `Bunkhouse` advances its `RiseSprite` clip, shows `BuildProgressBar`, emits `BuildDust` while workers construct, stops `BuildDust` on `Paused`, resumes `BuildDust` on `Resume`, keeps mid-build click picking valid, and cleans up on completion and Restart.
  - Reuse `_capture_at_1x` (gated by `SmokeHelpers.capture_enabled()`, zero overhead in headless CI) to capture all eight 1280×720 stills at ~0%, ~33%, ~66%, and 100% for both the 2×2 `Bunkhouse` and the 3×3 `Barracks` (`construction-2x2-0`, `construction-2x2-33`, `construction-2x2-66`, `construction-2x2-100`, `construction-3x3-0`, `construction-3x3-33`, `construction-3x3-66`, `construction-3x3-100`), slowing the Barracks build window only when capture is enabled.
  - Before each 100% capture, explicitly wait for `FadingSite` to leave the tree (`view.get_node_or_null("FadingSite") == null`) and yield a rendered frame so the 100% still reflects the post-fade finished building.
- [ ] Verify all seven headless Godot smokes pass at Checkpoint C.

## D. End-to-end acceptance (MCP — automated, no human gate)

- [ ] **No sim diff & Rust gates:** Confirm both `git diff --exit-code <base-sha>...HEAD -- crates/grus-sim/` and `git diff --exit-code HEAD -- crates/grus-sim/` exit `0`, and run:
  - `cargo fmt --all -- --check`
  - `cargo clippy --workspace --all-targets --locked -- -D warnings`
  - `cargo clippy -p grus-godot --all-targets --features e2e --locked -- -D warnings`
  - `cargo test --workspace --locked`
  - `cargo test -p grus-godot --lib --features e2e --locked -- --test-threads=1`
- [ ] **All seven headless Godot smokes:** Stage the built GDExtension, run `godot --headless --path godot --import`, and run all seven scenes requiring exit `0` and exact `*_OK` + `SMOKE_STRUCTURE_AUDIT source_bytes=editor` markers:
  - `smoke_test.tscn`, `reset_test.tscn`, `economy_smoke_test.tscn`, `combat_lifecycle_smoke_test.tscn`, `wave_smoke_test.tscn`, `defenses_smoke_test.tscn`, `underground_smoke_test.tscn`.
- [ ] **Exported-build E2E & hosted CI (single Linux x86_64 platform):** Verify via GitHub MCP that hosted CI on the final PR head is green across `rust-build-lint`, `unit-tests`, `survival-balance`, and `e2e` (including all seven smokes, exported smoke, and `e2e_boot` with `GRUS_E2E_BINARY` pointing to the real exported binary).
- [ ] **Real 1280×720 captures & MCP visual parity against `construction_rising.png`:**
  - Execute windowed `economy_smoke_test.tscn` at 1280×720 with `GRUS_CAPTURE_DIR` set to collect all eight stills (~0%, ~33%, ~66%, 100% for the 2×2 `Bunkhouse` and 3×3 `Barracks`, with 100% stills taken after `FadingSite` leaves the tree).
  - Inspect all eight captures via MCP against `construction_rising.png` from `HPA-1206` and verify:
    - 0% shows the construction-site sprite and empty progress bar with no finished facade.
    - ~33% and ~66% reveal the finished painted building bottom-up over the site sprite with dust puffs while building, readable unclipped progress bar, no z-fighting, and properly seated bars.
    - 100% shows the finished painted building with the site faded out, progress bar hidden, and dust stopped.
- [ ] Update `README.md` (HPA-697/HPA-1206 presentation note) if needed and record all verification commands, outputs, CI run links, and visual-parity results in this PR description.
