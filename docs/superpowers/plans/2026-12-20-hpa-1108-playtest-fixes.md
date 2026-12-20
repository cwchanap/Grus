# HPA-1108 — Playtest fixes implementation plan

[Linear issue](https://linear.app/cwchanap/issue/HPA-1108/playtest-fixes-gate-repair-pacing-hud-clarity-fog-sound-mix-music-and) · [Design](../specs/2026-12-20-hpa-1108-playtest-fixes-design.md)

One PR on `jack65786656/hpa-1108-playtest-fixes-gate-repair-pacing-hud`, opened as a draft. Checkpoints A–F are separate commits. A, B and C need no assets. D, E and F need `dvc pull`. Each checkpoint ends with the workspace suite green, so a later failure points at one checkpoint.

- [ ] **Assets first.** Run `dvc status`, then `dvc pull -j 4`, and confirm `dvc status --json` is `{}`. The audio OGGs and the painted PNGs exist only after this step.

## A. Repair and lost Gates (`grus-sim`)

- [ ] `catalog.rs`: add `REPAIR_HP_PER_BUILDER_SECOND = 25.0`, `REPAIR_HP_PER_SCRAP = 5` and `pub fn repairable(kind) -> bool` (Wall, Gate).
- [ ] `buildings.rs`:
  - Add the `RepairProgress(f32)` component.
  - Add `repair_sites_in_id_order` (completed, repairable, `Health.current < max`).
  - In `sweep_idle_workers`, visit repair sites after construction sites. Use `auto_staff_candidates(.., idle_only = false)` and skip repair sites while the team's Scrap is 0.
  - In `step_construction_tick`, heal repair sites that have working builders: pay 1 Scrap through `try_spend` per `REPAIR_HP_PER_SCRAP` of progress, and cap at max.
  - Release builders through `release_completed_sites` when a site reaches full health or a payment fails.
  - Construction sites keep their exact current behaviour.
- [ ] `combat.rs` `destroy_building`: push a dying Gate's cell into `LostGates`. `buildings.rs` `claim_footprint_cells`: remove claimed cells from `LostGates`. `fixture.rs` `clear_match_world`: remove the resource. Export `LostGates` from `lib.rs`.
- [ ] Unit tests (`buildings/tests.rs`, `combat/tests.rs`):
  - An idle worker is picked before a gatherer, and there are at most 4 builders.
  - The heal rate scales with arrived builders up to 4. Walking builders add nothing.
  - Each payment is exactly 1 Scrap per 5 HP, and health never goes above max.
  - At full health, gatherers return to their remembered source.
  - A failed payment releases the builders, and a team with 0 Scrap is never staffed.
  - Non-repairable kinds, construction sites and Team 2 are never repair sites.
  - Destroying a building mid-repair releases its builders.
  - A Gate's death records its cell. Placing a Wall or Gate on that cell clears it. A reset clears the list.
- [ ] Add one `system_order.rs` case: a Gate damaged in this tick's combat heals in this tick's construction when builders are working.
- [ ] Run `cargo test -p grus-sim`, then the llvm-cov gate.

## B. Explored city at start

- [ ] `visibility.rs`: add `pub fn explore_area(world, team, area: Footprint)`. It touches the explored set only, bumps the revisions on change, and does nothing without a `VisibilityMap`. `fixture.rs`: add `pub fn starting_city_area()` (interior plus ring). Export both.
- [ ] Bridge (`crates/grus-godot/src/lib.rs`): add `seed_survival_world(world)`, which runs `seed_match_world(world, seed_survival)` and then `explore_area`. Replace the two `seed_match_world(world, seed_survival)` calls (`setup_fixture` and the reset path) with it. The benchmark seed stays as it is.
- [ ] Tests:
  - `visibility/tests.rs`: the area becomes Explored, not Visible, and cells outside stay Unexplored.
  - Walled-Start case: the inner deposits, deposit 14 included, are Explored. Deposits 20/21 and the Gates are Visible. Deposits 23 and 29 and the entry anchors are Unexplored.
  - A bridge unit test checks that boot and reset both explore the city.
- [ ] Smokes (fog premises change on purpose):
  - `smoke_test.gd`: the scout leg (`EXPANSION_SALVAGE_ID`, around line 9048) moves to an exterior Scrap deposit (23 or 29, whichever the corridor reaches), with positions read from live views.
  - `reset_test.gd` (lines 71–108): the scout deposit becomes the exterior one, and the Unexplored threshold drops to 2/3 (`unexplored * 3 >= size * 2`).
  - `economy_smoke_test.gd` HPA-473 leg (around line 3423): drop the "boots Unexplored" premise and assert the inner salvage is Explored at boot.
  - `wave_smoke_test.gd` and `combat_lifecycle_smoke_test.gd`: re-check any Start-fog expectation that names deposit 14.

## C. Pacing journeys and tuning

- [ ] Add `crates/grus-sim/tests/match_pacing.rs`, with both tests `#[ignore]` and run in release. A shared scripted player does the following:
  - Runs `seed_survival` with `VisibilityMap` + `explore_area`, a Start session, and `start_match`.
  - Assigns Gather to 1 Coal and 3 Scrap workers.
  - Trains Workers at the RC up to the starting population cap of 10, sending each new one to the nearest safe source.
  - Excavates whenever affordable. At L3 it builds the Tap, then Labs.
  - Once the first Lab is down, places two Gun Turrets inside each Gate, as soon as each is affordable.
  - Every purchase goes through `apply_player_command`. Nothing is injected.
- [ ] `research_greedy_wins_in_window`: Labs fill every completed slot, and digging continues. Assert Victory, and `2_280.0 <= t <= 2_700.0`.
- [ ] `three_lab_casual_reaches_late_waves`: stop at 3 Labs on L3. Run to Result or wave 25. Assert the next wave passed 15 while Playing, and that Scrap never stayed above 10,000 for 60 continuous seconds.
- [ ] Both tests print a timeline with `--nocapture`: research %, Scrap, live builders on repair, lost Gates, and wave.
- [ ] Set RC `max_health` to 3,000 and `RESEARCH_TARGET_POINTS` to 32,000. Run `cargo test -p grus-sim --release --locked --test match_pacing -- --ignored --nocapture`. Tune levers in the spec's order and re-run until both pass. Record each run's lever values and results for the PR description. If repair drains gatherers (economy stalls during waves), switch repair staffing to idle-only and record that decision.
- [ ] `survival_balance.rs`: re-run with automatic repair, and set `SURVIVAL_DEADLINE_WAVE` and `FINAL_WAVE` to the measured outcome while keeping "falls without player input". Add the RC check: the first `CombatEvent` that hits the RC comes at least 45 s before Defeat.
- [ ] Update the catalogue regression tests (`catalog/tests.rs`) and any research or unlock tests that pinned 800 HP or 24,000 points.
- [ ] `underground_journey` must stay green unchanged. L1–L3 are not tuning levers.
- [ ] `.github/workflows/ci.yml` survival-balance job: run `--test survival_balance --test match_pacing` in the same release step.

## D. HUD clarity

- [ ] Bridge:
  - Add `fn reject_text(RejectReason) -> &'static str`, an exhaustive match in plain words. Examples: InsufficientResources "not enough resources"; Occupied "something is in the way"; Unexplored "you haven't explored there"; PopulationFull "population is full — build a Bunkhouse or Shelter".
  - Add a camel-case `display_name` helper.
  - Change `format_command_result`, the placement feedback (around lines 2541–2551) and `drain_route_reject_feedback` to the spec's prefixes.
  - For an `Occupied` placement, name the building in the way.
  - Add `reject_text` to `placement_preview`.
  - Update the Rust tests at about lines 3897, 3925, 3938, 4022, 4067, 4488, 4835 and 5182. Add one test that walks every `RejectReason` and asserts that no `reject_text` contains a `CamelCase` identifier.
- [ ] `action_tile.tscn` and `frostline_hud.gd` `_build_common_tiles`: add the `Name` Label strip and set `icon_max_width` to 36. Tiles stay 86×72.
- [ ] `frostline_theme.tres`: give `TooltipPanel/styles/panel` its own `StyleBoxFlat` (12 px content margins).
- [ ] `main.tscn` `HUD/CommandStatus`: add a dark `StyleBoxFlat` `normal` style, and let the width follow the text.
- [ ] `battlefield_controller.gd`:
  - Rebuild `PlacementPreview` as a Node3D with a footprint quad, a sprite and a ring. Ring: a `ShaderMaterial` dashed circle on a `QuadMesh` (`FACE_Y`) with radius = catalogue `range`, plus a `Label3D` "Range N".
  - Show the ghost on `_on_build_pressed`, not only after the first mouse move.
  - Use `reject_text` on the click path.
  - Use display names in the queued, armed and "Placing X: …" strings.
  - Cache building ranges from the catalogue.
- [ ] `building_view.gd`: extract the static `layout_painted_sprite(sprite, width, depth, pitch)` and `sprite_pitch_degrees(viewport)`. The instance path calls them, and its behaviour does not change.
- [ ] `frostline_hud.gd` research card: while `eta_seconds >= 5400` show "N% · R.R points/s". `smoke_helpers.research_label_eta_seconds` returns -1 in that state.
- [ ] Smoke updates. Change exact strings to the new words; keep `begins_with` checks on the new prefixes.
  - `combat_lifecycle_smoke_test.gd`: lines 879–965 and 2496–2499 (status strings), and 899–935 (ETA vs rate).
  - `defenses_smoke_test.gd`: lines 684 and 690.
  - `economy_smoke_test.gd`: lines 1553, 1561, 1975, 2875–2973 and 2895.
  - `smoke_test.gd`:
    - status strings at lines 8754, 9841, 9927, 10049, 10466, 10644 and 10687;
    - tile assertions at lines 2108–2178 (`Name` label equals the display name and fits the tile; `icon_max_width >= 36`);
    - menu layout at lines 2236+ (unchanged geometry);
    - research ETA probes at lines 5340–5367 and 10279–10310 (rate text above 90 minutes, ETA below);
    - the tooltip theme (a `StyleBoxFlat` with content margins of 12 or more);
    - a ghost leg: arm a Gun Turret, and assert the sprite texture path, the ring radius of 8, valid and blocked tints, and the hidden state after Esc.
  - `underground_smoke_test.gd`: line 567.

## E. Sound variety, position, mix and music

- [ ] `combat_fx.gd`:
  - Wrap combat one-shots in `AudioStreamRandomizer` (`random_pitch = 1.06`, `random_volume_offset_db = 1.5`).
  - Change the signature to `play_cue(cue_id, at := Vector2.INF)`.
  - Add `listener_focus`, `listener_radius`, a pure `distance_db(at)` and `FAR_DB = -12.0`.
  - Add the `prep_theme` and `wave_theme` rows (loop, no throttle, polyphony 1).
  - Add `set_music(phase, wave)` with a 1.5 s fade on track change, and duck by 10 dB for the horn's length inside `play_cue("wave_horn")`.
  - `clear_all` and `stop_and_drain` also kill the music tweens.
- [ ] Measure loudness. For each cue file, run `ffmpeg -nostats -i <file> -af ebur128 -f null -` and set `volume_db = tier target − file LUFS` using the spec's tiers. Record the measured LUFS and final `volume_db` in `godot/assets/audio/README.md`, replacing "In-game levels are for HPA-1108".
- [ ] `battlefield_controller.gd`:
  - Pass the event's `Vector2(x, y)` to combat cues.
  - Extract `_camera_focus()` from `_clamp_camera_to_map`, and set `_fx.listener_focus` and `_fx.listener_radius` each frame.
  - Cache the wave number from `wave_snapshot`, and call `_fx.set_music(_wind_phase(), wave)` beside `set_wind_phase` in `_process`.
- [ ] Smokes:
  - `combat_lifecycle_smoke_test.gd`:
    - `_players.size()` becomes 20, with `EXPECTED_CUE_STREAMS` gaining both music rows (loop true).
    - Path checks read `stream.get_stream(0)` for randomized rows. Assert that every combat one-shot is an `AudioStreamRandomizer` with `random_pitch > 1.0`.
    - Assert `distance_db(focus) == 0`, `distance_db(far gate) < distance_db(on-screen point)`, and `distance_db(map corner) >= FAR_DB`.
    - Music during the journey: the prep theme plays in Playing before wave 1, the wave theme plays and the prep theme stops after wave 1, the track is paused in Paused, nothing plays on Result, and nothing plays after restart until START.
  - `smoke_test.gd` START leg: the prep theme starts after the intro closes and not during the intro.
  - `shutdown_quit_test.gd`: re-run unchanged. The drain covers the 20 players.

## F. Painted Walls, Gates, lost Gates and ruins

- [ ] `building_view.gd`:
  - Remove `MODELS` and the GLB branch.
  - Add Wall and Gate to the painted textures, keyed by `wall_shape` (default `horizontal`), and add `set_wall_shape(shape)`.
  - The health bar uses the sprite path.
- [ ] `battlefield_controller.gd` `_index_views`: when the Wall/Gate id signature (count plus id sum) changes, compute shapes with the spec's neighbour rule and call `set_wall_shape`. Add a focused GDScript unit check of the rule (straight run, corner, T-junction, lone wall, E/W and N/S Gates) in the main smoke.
- [ ] Add `godot/scripts/lost_gates.gd` as a node in `main.tscn` under the battlefield. Each frame it reconciles `GrusBridge.lost_gate_cells()` into one `gate_destroyed.png` sprite per cell. Add the bridge `#[func] lost_gate_cells()` with a Rust unit test.
- [ ] `ruins.gd`: use the three ruin PNG sprites at 4×4 through `layout_painted_sprite`, keeping one child per rect and the same cycle order.
- [ ] Delete `godot/assets/structures/wall.glb`, `gate.glb` and `godot/assets/winter/{collapsed_building,wrecked_vehicle,frozen_debris}.glb` (with their `.dvc` and `.import` files) once `grep` finds no references. Update `godot/assets/structures/README.md`.
- [ ] Smokes:
  - `smoke_helpers.gd` `building_model_error`: every kind is painted.
  - `smoke_test.gd`:
    - import checks at lines 5797–5810 and 5969–5976 become `_assert_painted_import` for the nine new PNGs;
    - delete `_assert_gate_corridor`, `_assert_wall_gate_contact` and `_assert_wall_gate_run`;
    - keep the `SMOKE_STRUCTURE_AUDIT source_bytes=editor` line, which CI greps;
    - the ruin checks at lines 5684–5720 assert one `Sprite3D` per rect with a ruin texture and quad width = `cells.x`.
  - `economy_smoke_test.gd` `_overlay_is`: Wall/Gate sprites are WHITE.
  - `wave_smoke_test.gd` `_painted_unit_occlusion_error`: put the behind probe on the north cell edge and set the overlap threshold to what the 488 px art really covers. It must still assert depth order both ways. Do not stretch the art to pass.
  - `combat_lifecycle_smoke_test.gd` at Defeat: at least one lost Gate exists, and every `lost_gate_cells()` entry has exactly one `gate_destroyed` sprite at its cell.

## G. Docs

- [ ] Update `README.md`:
  - the new research target and RC HP;
  - repair (staffing, rate, cost);
  - the explored city at start;
  - the HUD changes;
  - audio tiers and music;
  - painted Walls, Gates and ruins;
  - the measured pacing and `survival_balance` results, replacing the "24,000" mentions and the HPA-1352 fog sentence.
- [ ] `CLAUDE.md`: fix the "deposit 14 … stay Unexplored" invariant, and add `match_pacing` to the commands list.

## E2E acceptance criteria (agent-run, via MCP)

Every check runs through Bash, GitHub MCP and image inspection. There are no manual steps. Single platform: macOS for local runs, Linux in CI.

- [ ] **Rust:** these all pass, with output pasted in the PR:
  - `cargo fmt --all -- --check`
  - both `cargo clippy` lines from CLAUDE.md
  - `cargo test --workspace`
  - `cargo test -p grus-godot --lib --features e2e --locked -- --test-threads=1`
  - the llvm-cov gate at 90% or higher
- [ ] **Backend E2E (pacing and repair):** `cargo test -p grus-sim --release --locked --test match_pacing --test survival_balance -- --ignored --nocapture` passes. Required results:
  - greedy Victory in [2,280, 2,700] s;
  - casual past wave 15 with no 60 s stretch above 10,000 Scrap;
  - the RC lasts at least 45 s from first hit to Defeat;
  - the timelines show Gates repaired (HP rising with Scrap spent).
- [ ] **Godot smokes:** stage the library, run `godot --headless --path godot --import`, then run all seven scenes (`smoke_test`, `reset_test`, `economy_smoke_test`, `combat_lifecycle_smoke_test`, `wave_smoke_test`, `defenses_smoke_test`, `underground_smoke_test`). Each must exit 0 and print its `*_OK` marker. `SMOKE_STRUCTURE_AUDIT source_bytes=editor` must still print. Re-run `shutdown_quit_test` too.
- [ ] **Exported-build E2E:** export `Linux x86_64` and run `GRUS_E2E_BINARY=<path> cargo test -p grus-godot --features e2e --test e2e_boot --locked -- --test-threads=1` in CI. Use GitHub MCP to confirm `rust-build-lint`, `unit-tests`, `survival-balance` and `e2e` are green on the PR head.
- [ ] **Loudness check:** a Bash one-off measures each cue file with ffmpeg `ebur128`, adds its `volume_db` from `combat_fx.gd`, and asserts all of the following:
  - each alert is at least 3 LU louder than every combat cue;
  - `freeze_warning` is louder than `brute_attack`;
  - every combat cue is within ±1 LU of its tier target;
  - the music bed is below every combat cue.

  Paste the table into the PR.
- [ ] **Visual parity with Boards A and B (mock-ups on the ticket):**
  - Add `GRUS_CAPTURE_DIR` captures, through `SmokeHelpers.capture_frame`, to the main smoke:
    - Board A: the City menu open with the Bunkhouse tooltip shown and a "Can't build there: …" plate after a blocked click on the RC.
    - Board B: a Gun Turret armed near the North Gate showing the ghost, range ring, plate and research rate.
  - Run the smoke windowed at `--resolution 1280x720` and again at `1920x1080` (four PNGs).
  - Inspect each PNG with an image MCP tool against the board image and confirm each pin:
    - Board A pin 1: tile names. Pin 2: the tooltip's last line is inside its frame with padding. Pin 3: the dark plate with plain words.
    - Board B pin 1: Defense tile names. Pin 2: the sprite ghost on its footprint. Pin 3: the dashed ring reaching 8 cells, with a "Range 8" chip. Pin 4: the plate. Pin 5: "points/s".
- [ ] **Screenshot check, world art:** capture at default zoom and 1920×1080:
  - the North Gate run;
  - a ring corner;
  - the west (vertical) Gate;
  - a ruin cluster;
  - the city interior at Start;
  - one lost Gate (combat lifecycle journey, Defeat frame).

  Inspect them via MCP and confirm:
  - painted seamless walls with no checkered film strip;
  - correct horizontal, vertical and corner tiles;
  - a gatehouse on each Gate;
  - an obvious broken-Gate sprite;
  - textured ruins;
  - no black fog inside the ring.
- [ ] **PR record:** the PR description lists the tuning runs (lever values and measured times), every command run with its result, CI links, and the capture-to-board verdicts.
