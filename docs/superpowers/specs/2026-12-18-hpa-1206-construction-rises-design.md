# HPA-1206 — Construction rises as it is built: Design spec

[Linear issue and mockup (`construction_rising.png`)](https://linear.app/cwchanap/issue/HPA-1206/construction-rises-as-it-is-built) · [Implementation plan](../plans/2026-12-18-hpa-1206-construction-rises.md)

## 1. Goal and scope

An unfinished painted building currently shows only the shared `construction_site.png` sprite and swaps to its finished sprite in a single frame on completion. Make construction visually rise from the bottom up as progress accumulates, using only the art already in the repository.

### In scope
- **Bottom-up rising reveal** for the eight painted building kinds (`ResearchCenter`, `Barracks`, `Bunkhouse`, `Depot`, `CoalFurnace`, `GunTurret`, `FlameTower`, `CrystalLance`) over the shared construction-site sprite.
- **Site fade-out on completion** when a live unfinished painted building transitions `complete: false -> true`.
- **Value-gated, coarse-step progress and active-builder state push** from the Rust bridge (`crates/grus-godot/src/lib.rs`) alongside existing `complete` and `cold` flags.
- **In-world construction feedback** while unfinished: lightweight dust puffs while at least one worker is actively constructing (`WorkerTask::Constructing`), and a compact in-world progress bar.
- **Correct mid-build picking and health-bar seating** across 0–100% progress, including damaged unfinished sites.
- **Updated Godot smokes** for the site-to-finished contract and **real 1280×720 captures** at ~0%, ~33%, ~66%, and 100% for a 2×2 building and the 3×3 `Barracks`.

### Explicit non-goals
- **No `crates/grus-sim/` changes:** Construction rules, builder caps, and balance stay untouched.
- **No new art or audio assets:** No per-building stage PNGs, no particle textures, and no new SFX.
- **Wall and Gate keep today's representation:** Both stay on the shared `construction_site.png` sprite while unfinished and swap to `wall.glb` / `gate.glb` on completion, with no rising painted sprite.
- **No backward-compatibility shims:** Update all `BuildingView.set_state` call sites directly in this single PR rather than preserving a 2-argument legacy wrapper.
- **No custom shaders or runtime texture blitting:** Use stock Godot `Sprite3D` region clipping, `Tween`, and procedural `CPUParticles3D`.

## 2. Bridge push contract (`crates/grus-godot/src/lib.rs`)

Preserve the one-way Bevy → Godot presentation boundary and the existing `update_building_view_states` system (scheduled in `Update` alongside `update_health_bars` and `update_worker_view_states`).

### Quantization and active-builder derivation
- Add `const CONSTRUCTION_PROGRESS_STEPS: u8 = 20;` (5% increments: `0.00, 0.05, ..., 0.95, 1.00`).
- Pure helper `building_progress_step(progress_seconds: f32, build_seconds: u32, complete: bool) -> u8`:
  - `complete == true` → `CONSTRUCTION_PROGRESS_STEPS` (`progress = 1.0`).
  - `complete == false`: if `build_seconds == 0`, return `0`; otherwise `((progress_seconds / build_seconds as f32).clamp(0.0, 1.0) * CONSTRUCTION_PROGRESS_STEPS as f32).floor() as u8`, clamped to `0..(CONSTRUCTION_PROGRESS_STEPS - 1)` (`0..=19`, max `0.95`) so an unfinished building never looks 100% finished or triggers completion early.
- Derive active construction once per `update_building_view_states` pass from live `(&Unit, &WorkerTask)` queries: collect `(unit.team, building)` for every `WorkerTask::Constructing { building, .. }` into a transient `HashSet<(TeamId, BuildingId)>`. Gate `actively_building` on `gameplay_active(world)` and `!complete`, so dust stops automatically during `Start`, `Paused`, `Result`, worker departure, or completion.

### Value-gated dispatch
- Extend `BuildingLastViewState` from `{ complete: bool, cold: bool }` to:
  ```rust
  #[derive(Component, Debug, Clone, Copy, PartialEq, Eq)]
  struct BuildingLastViewState {
      complete: bool,
      cold: bool,
      progress_step: u8,
      building: bool,
  }
  ```
- Only call Godot when `last_state != Some(&state)`:
  ```gdscript
  set_state(complete: bool, cold: bool, progress: float, actively_building: bool)
  ```
  where `progress = f32::from(state.progress_step) / f32::from(CONSTRUCTION_PROGRESS_STEPS)`.
- Steady completed buildings (including the 397 seeded survival buildings) incur zero dynamic Godot calls after their initial attach. Each building under construction triggers at most ~20 progress pushes over its entire build time.

## 3. Building view presentation (`godot/scripts/building_view.gd` & `godot/scenes/building_view.tscn`)

### Node hierarchy and existing-contract preservation

`battlefield_controller.gd` (`_view_art_bounds`, `_model_ray_hit_depth`), `smoke_helpers.gd` (`view_art_error`, `building_model_error`), and `economy_smoke_test.gd` (`_overlay_is`) inspect `GeometryInstance3D` / `Sprite3D` / `MeshInstance3D` descendants under `Model`, and `smoke_test.gd` asserts that styled `BuildingView`s stop polling `_process` (`is_processing() == false`).

Keep all non-art feedback and completion fade-outs **outside `Model`**:

```text
BuildingView (Node3D, scaled (w, 1, h) by Rust)
├── Model (Node3D, counter-scaled (1/w, 1, 1/h) for sprite kinds)
│   ├── SiteSprite (Sprite3D)      # unfinished: construction_site.png (index 0)
│   └── RiseSprite (Sprite3D)      # unfinished painted kinds only: clipped <kind>.png
├── HealthBar (MeshInstance3D)     # existing bar, seated above highest visible art
├── BuildProgressBar (Node3D)      # sibling outside Model; visible only while !complete
├── BuildDust (CPUParticles3D)     # sibling outside Model; emitting while !complete && actively_building
└── FadingSite (Node3D, transient) # created only on live false -> true transition, tweened & freed
```

- **Completed painted building:** `Model` contains **exactly one** `Sprite3D` (`<kind>.png`, unclipped, `render_priority = 0`, no nudge). This keeps `sprites[0]`, `_overlay_is`, `_attacker_muzzle_position`, `_roof_pick_point`, and `SmokeHelpers.building_model_error(..., true)` working immediately on the frame `set_state(true, ...)` lands.
- **Wall and Gate:** `Model` contains only `SiteSprite` while `!complete` and swaps to `wall.glb` / `gate.glb` on completion (no `RiseSprite`, no `FadingSite`). `BuildProgressBar` and `BuildDust` remain on `BuildingView` so unfinished Wall/Gate sites still display standard in-world build progress and active-builder dust without altering their model swap.

### Bottom-up rising reveal (KISS — stock `Sprite3D` region clipping)
- Reuse `BuildingView`'s shared file-backed `BitMap` cache (`ALPHA_THRESHOLD = 0.1`, never caching anonymous runtime `ImageTexture`s) to cache each painted texture's opaque vertical span `[opaque_top_row, opaque_bottom_row]`.
- Configure `RiseSprite` with `centered = false` and `offset = Vector2(-0.5 * tex_w, 0.0)` (matching `unit_view.gd`), pitched `-_sprite_pitch_degrees()` around X, anchored directly at the front footprint edge `(0.0, GROUND_LIFT, 0.5 * depth) + basis.z * RISE_DEPTH_NUDGE` (`RISE_DEPTH_NUDGE = 0.005`), with `render_priority = 1`, `shaded = false`, `billboard = BILLBOARD_DISABLED`, `alpha_cut = ALPHA_CUT_OPAQUE_PREPASS`, and `cast_shadow = SHADOW_CASTING_SETTING_OFF`.
  - Why both `RISE_DEPTH_NUDGE` and `render_priority = 1`: under `gl_compatibility` with `ALPHA_CUT_OPAQUE_PREPASS`, pixels with `alpha == 252/255 < 0.99` render in the alpha-blended pass while `>= 253/255` write prepass depth. Setting both a small camera-axis offset and higher `render_priority` guarantees `RiseSprite` cleanly covers `SiteSprite` across all texels without z-fighting.
  - Why `centered = false`: shrinking `region_rect.size.y` keeps `local.y = 0` pinned to the front ground edge at every progress value, so the building grows strictly upward from its foundation.
- Clip `RiseSprite` across the finished texture's **opaque span** (keeping bottom transparent padding in the region so ground alignment stays exact):
  - `progress <= 0.0`: `RiseSprite.visible = false`.
  - `0.0 < progress < 1.0`: `cut_y = clampi(int(roundf(lerpf(float(bottom_row + 1), float(top_row), progress))), top_row, bottom_row + 1)`, `region_enabled = true`, `region_rect = Rect2(0.0, float(cut_y), float(tex_w), float(tex_h - cut_y))`, `RiseSprite.visible = true`.
- **In-place progress updates:** Progress changes while `!_complete` update `RiseSprite`, `BuildProgressBar`, `BuildDust`, and bar seating **in place without rebuilding `Model`**.

### Completion fade-out without re-enabling `_process`
- On a live `false -> true` transition for a painted kind (where `_styled_kind != ""` and a previous site `Model` exists):
  1. Extract/clone the site `Sprite3D` into a sibling `FadingSite` holder positioned slightly behind the finished sprite (`-basis.z * 0.005`, `render_priority = -1`).
  2. Immediately attach the fresh single-sprite finished `Model` (so `finished_model != site_model` and `building_model_error(..., true)` passes synchronously).
  3. Animate `FadingSite`'s sprite `modulate:a` from `1.0` to `0.0` over `0.35 s` using `create_tween().set_ignore_time_scale(true)` (matching `combat_fx.gd`'s corpse fade), then `queue_free()`. `set_process(false)` stays off, preserving `not view.is_processing()`.
- **Seeded/early-complete spawns:** When the first `set_state` arrives with `complete == true` (e.g. seeded Research Center or restart), attach only the finished `Model` with no `FadingSite`.
- **100% capture timing:** Because the `Model` swap precedes the fade-out by design, 100% screenshot capture hooks must wait for `FadingSite` to leave the tree (`view.get_node_or_null("FadingSite") == null`) before capturing the next rendered frame.

### In-world `BuildProgressBar` and `BuildDust`
- **`BuildProgressBar` (`building_view.tscn` sibling outside `Model`):**
  - Compact two-mesh unshaded 3D bar (`Back` dark slate `BoxMesh`, `Fill` bright Frostline amber/cyan `BoxMesh`), visible strictly while `!_complete`.
  - Fill scales left-to-right with `clampf(_progress, 0.0, 1.0)` (left-anchored so 0% shows an empty dark track and 100% fills the track before hiding on completion).
- **`BuildDust` (`building_view.tscn` sibling outside `Model`):**
  - `CPUParticles3D` using a small procedural `SphereMesh` with an unshaded transparent `StandardMaterial3D` (`cast_shadow = SHADOW_CASTING_SETTING_OFF`, pale snow/dust color fading out over ~0.6 s lifetime, ~10 particles, low upward velocity).
  - `emission_shape = EMISSION_SHAPE_BOX` with `emission_box_extents = Vector3(0.45, 0.06, 0.45)` in `BuildingView`-local space so Rust's `(w, 1, h)` root scale automatically sizes the dust bed to the building footprint.
  - `emitting = (not _complete) and _actively_building`.

## 4. Picking and health-bar seating mid-build

- **Region-aware texel conversion (`building_view.gd`):**
  - Update `sprite_pixel_from_local(sprite, local)` so when `sprite is Sprite3D and sprite.region_enabled`, the computed in-region `(col, row)` adds `sprite.region_rect.position` before returning full-texture coordinates for `pixel_opaque(sprite.texture, pixel)`.
  - Update `sprite_local_from_pixel(sprite, pixel)` symmetrically by subtracting `sprite.region_rect.position` when `region_enabled` is true.
  - Because `battlefield_controller._model_ray_hit_depth` already iterates every rendered `GeometryInstance3D` under `Model` (and skips `not BuildingView.art_rendered(...)`), an unfinished building automatically tests `SiteSprite` and (when visible) the clipped `RiseSprite`, hitting opaque art on either and rejecting transparent corners.
  - **Isolating the reveal in tests:** A pick test on a pixel that is also opaque on `SiteSprite` (or falls back to the 20 px `depth = INF` center radius) cannot catch a broken `region_rect` offset. Test picking on a **Depot-opaque, site-transparent** texel whose row lies between two mid-build cuts: require no finite-depth hit at that screen point before the reveal crosses it, a finite-depth hit on the same `Model` instance after the reveal crosses it, and a transparent-in-both-layers miss.
- **Transform-resize resilience (`_notification(NOTIFICATION_TRANSFORM_CHANGED)`):**
  - Re-apply layout to all `Sprite3D` children under `Model` (preserving `RiseSprite`'s bottom-anchor, clip rect, and depth nudge), clear `_cached_art_bounds`, and re-seat bars.
- **Dynamic bar seating with camera-up spacing (`_seat_health_bar()`):**
  - Re-run on attach, resize, `complete` flip, and `progress` change.
  - Scan all rendered `Sprite3D` children under `Model` to find the highest visible opaque pixel in `BuildingView`-local coordinates:
    - For an unclipped sprite, use `opaque_top_pixels(sprite.texture)`.
    - For a clipped `RiseSprite`, use the first opaque row at or below `cut_y` (bounded by `max(opaque_top_row, cut_y)`).
  - **Screen-space non-overlap math:** `BuildingView` scales Z by footprint depth `d` (`2..4`), so a box mesh with local half-extents `(hy, hz)` projects along camera-up (`up_world = Vector3(0, cos(pitch), -sin(pitch))`) by:
    ```text
    half_up(hy, hz, d) = hy * cos(pitch) + (hz * d) * sin(pitch)
    ```
    For `HealthBar` (`size = (1, 0.12, 0.16)`), `half_up` is already `0.165` at `d = 2` and `0.229` at `d = 3`, so a naive local-Y delta of `0.20` (`0.118` along camera-up) overlaps on screen.
  - **Seating rule:**
    - When `_complete`: hide `BuildProgressBar` and seat `HealthBar` at `Vector3(view_local.x, view_local.y + 0.15, view_local.z)` (unchanged existing contract).
    - When `!_complete`: seat `BuildProgressBar` above the art top along `up_world` by `progress_half_up + BAR_ART_GAP`, and seat `HealthBar` above `BuildProgressBar` along `up_world` by `progress_half_up + health_half_up + BAR_STACK_GAP` (`BAR_ART_GAP` / `BAR_STACK_GAP` ≈ `0.08` world units), converting each world-space displacement into `BuildingView`-local coordinates via `global_transform.affine_inverse().basis * displacement` (dividing Z by `scale.z`).
    - Because live sites spawn at full health (`HealthBar` hidden), damaged-site bar separation must be verified via staged 2×2 and 3×3 probes calling `set_health_ratio(0.45)` and asserting disjoint projected screen-space mesh rectangles, both strictly above the projected art top.

## 5. Verification and acceptance summary

All acceptance criteria are automated and executable via MCP / CLI on Linux x86_64 (single desktop platform; zero human testing or sign-off):
- Zero simulation edits across the whole PR and working tree: both `git diff --exit-code <base-sha>...HEAD -- crates/grus-sim/` and `git diff --exit-code HEAD -- crates/grus-sim/` exit `0`.
- Rust formatting, Clippy (workspace + `e2e`), workspace tests, and serialized `grus-godot --lib --features e2e` tests pass, including new unit tests for `building_progress_step`, value-gating, and pause-gated `actively_building`, plus live Godot smoke validation of the 4-argument bridge call after rebuilding and staging `libgrus_godot.so`.
- All seven headless Godot smokes, exported-build `e2e_boot` (`GRUS_E2E_BINARY` set), and hosted GitHub Actions CI are green.
- Automated mid-build assertions verify rising `region_rect` progression without replacing `Model`, `BuildProgressBar` visibility/fill, `BuildDust` emission toggling with active builders and pause, isolated mid-build `RiseSprite` picking on a Depot-opaque / site-transparent texel between cuts, disjoint screen-space `BuildProgressBar` + `HealthBar` rects on staged damaged (`set_health_ratio(0.45)`) 2×2 and 3×3 sites, `FadingSite` cleanup, and unchanged Wall/Gate GLB behavior.
- Real 1280×720 captures (via `_capture_at_1x`, waiting for `FadingSite` to free before the 100% shot) at ~0%, ~33%, ~66%, and 100% for a 2×2 building (`Bunkhouse`) and the 3×3 `Barracks` are inspected via MCP for visual parity against `construction_rising.png`.
