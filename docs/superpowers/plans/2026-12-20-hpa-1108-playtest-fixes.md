# HPA-1108 — Playtest fixes implementation plan

[Linear issue](https://linear.app/cwchanap/issue/HPA-1108/playtest-fixes-gate-repair-pacing-hud-clarity-fog-sound-mix-music-and) · [Design](../specs/2026-12-20-hpa-1108-playtest-fixes-design.md)

One PR on `jack65786656/hpa-1108-playtest-fixes-gate-repair-pacing-hud`, opened as a draft. Checkpoints A–G are separate commits. A, C and the Rust half of B need no assets. B's Godot smoke updates, and all of D, E and F, need `dvc pull` and a Godot import. Each checkpoint ends with the workspace suite green, so a later failure points at one checkpoint.

- [ ] **Assets first.** Run `dvc status`, then `dvc pull -j 4`, and confirm `dvc status --json` is `{}`. The audio OGGs and the painted PNGs exist only after this step.

## A. Repair and lost Gates (`grus-sim`)

- [ ] `catalog.rs`: add `REPAIR_HP_PER_BUILDER_SECOND = 25.0`, `pub fn repairable(kind) -> bool` (Wall, Gate) and `pub fn repair_hp_per_scrap(kind) -> u32` (`max_health / cost.scrap`: Wall 240, Gate 20).
- [ ] `buildings.rs` site validation:
  - Split `validated_site_from_entity` into a construction-only validator, still used by `validate_resume_target` / `ResumeConstruction`, and `staffable_site`, used by `assign_builder` and `reassign_construction_legs`. `staffable_site` also admits completed, repairable, damaged buildings.
- [ ] Repair confinement (`map.rs`, `economy.rs`, `movement.rs`, `buildings.rs`):
  - `GridMap::find_path_within` and `reachable_until_within` take `area: Option<Footprint>` and expand only cells inside it (a bounds check). `find_path` and `reachable_until` delegate with `None`.
  - `pick_reachable_slot_inner` passes the area to its fast-path route and to its flood.
  - `MoveOrder` gains `confine: Option<Footprint>`, and every existing constructor passes `None`. `compute_route` and `refresh_route` route within it. The route-candidate and separation checks in `step_movement` reject cells outside it.
  - Repair assignments use `starting_wall_interior()`. Candidates must stand inside it, slots must be inside it, and the issued `MoveOrder` carries it. The repair search uses its own `ReachabilityCache`.
  - A worker with no reachable interior slot is skipped.
- [ ] `buildings.rs` staffing:
  - Add `repair_sites_in_id_order` (completed, repairable, `Health.current < max`).
  - `sweep_idle_workers` runs a repair pass after the construction pass, using `auto_staff_candidates(.., false)`.
  - The repair pass skips only workers that already have `ToConstruction` or `Constructing` (no `is_idle_worker` re-check) and passes `resume_source(world, entity)`.
  - Skip repair sites while the team's Scrap is 0. The construction pass is unchanged.
- [ ] `buildings.rs` healing in `step_construction_tick`:
  - Sort the collected buildings by `BuildingId`.
  - Repair sites with working builders accrue `RepairProgress` and pay 1 Scrap through `try_spend` per `repair_hp_per_scrap(kind)` HP, capped at max.
  - At full health or on a failed payment, release the builders through `release_completed_sites` and remove `RepairProgress`.
- [ ] Lost Gates:
  - `combat.rs` `destroy_building` pushes the cell into `LostGates` for a **completed** Gate only.
  - `claim_footprint_cells` takes `&mut World` (update its two callers) and removes claimed cells from `LostGates`.
  - `fixture.rs` `clear_match_world` removes the resource.
  - Export `LostGates` from `lib.rs`.
- [ ] Unit tests (`buildings/tests.rs`, `combat/tests.rs`):
  - Repair builders stay inside `starting_wall_interior()`. Each case checks every builder's actual cell on every tick until arrival or release:
    - the North Gate, the West Gate and a ring corner, with 4 builders available;
    - an adjacent breach: the North Gate destroyed and the Wall beside it damaged;
    - a map revision mid-walk (a building placed across the route) that forces a replan;
    - no free interior slot: the site is skipped and the worker keeps its old task.
  - `find_path_within(.., None)` matches `find_path` on the existing pathing tests.
  - An idle worker is picked before a gatherer. A gatherer keeps its source and returns to it at full health. There are at most 4 builders.
  - `ResumeConstruction` on a damaged completed Wall still rejects with `Locked`.
  - The heal rate scales with arrived builders up to 4, and walking builders add nothing.
  - A Wall repair pays exactly 1 Scrap per 240 HP and a Gate 1 per 20 HP. A full repair never costs more than the kind's build price, and health never goes above max.
  - A failed payment releases the builders and removes `RepairProgress`. A team with 0 Scrap is never staffed.
  - With 1 Scrap and two damaged sites, the lower `BuildingId` gets it.
  - Non-repairable kinds, construction sites and Team 2 are never repair sites.
  - Destroying a building mid-repair releases its builders.
  - A completed Gate's death records its cell, and a destroyed Gate site does not. Placing on the cell clears it. A reset clears the list.
- [ ] Add one `system_order.rs` case: a Gate damaged in this tick's combat heals in this tick's construction when builders are working.
- [ ] Run `cargo test -p grus-sim`, then the llvm-cov gate.

## B. Explored city at start

- [ ] `visibility.rs`: add `pub fn explore_area(world, map: &GridMap, team, area: Footprint)`. It adds only `map.in_bounds` cells to the explored set, bumps the revisions on change, and does nothing without a `VisibilityMap`. `fixture.rs`: add `pub fn starting_city_area()` (interior plus ring). Export both.
- [ ] Bridge (`crates/grus-godot/src/lib.rs`): add `seed_survival_world(world)`, which runs `seed_match_world(world, seed_survival)` and then `explore_area`. Replace the two `seed_match_world(world, seed_survival)` calls (`setup_fixture` and the reset path) with it. The benchmark seed stays as it is.
- [ ] Tests:
  - `visibility/tests.rs`: the area becomes Explored, not Visible; cells outside stay Unexplored; an area overlapping the map edge stores only in-bounds cells, and `packed_cell_states` does not panic.
  - Walled-Start case: the inner deposits, deposit 14 included, are Explored. Deposits 20/21 and the Gates are Visible. Deposits 23 and 29 and the entry anchors are Unexplored.
  - A bridge unit test checks that boot and reset both explore the city.
- [ ] Smokes (fog premises change on purpose; needs assets):
  - `smoke_test.gd`: the scout leg (`EXPANSION_SALVAGE_ID`, around line 9048) moves to an exterior Scrap deposit (23 or 29, whichever the corridor reaches), with positions read from live views.
  - `reset_test.gd` (lines 71–108): the scout deposit becomes the exterior one, and the Unexplored threshold drops to 2/3 (`unexplored * 3 >= size * 2`).
  - `economy_smoke_test.gd` HPA-473 leg (around line 3423): drop the "boots Unexplored" premise and assert the inner salvage is Explored at boot.
  - `wave_smoke_test.gd` and `combat_lifecycle_smoke_test.gd`: re-check any Start-fog expectation that names deposit 14.

## C. Pacing journeys and tuning

- [ ] Add `crates/grus-sim/tests/match_pacing.rs`, with both tests `#[ignore]` and run in release. A shared scripted player does the following:
  - Runs `seed_survival` with `VisibilityMap` + `explore_area`, a Start session, and `start_match`.
  - Gathers with 1 worker on Food, 1 on Coal and 2 on Scrap (safe sources from `MapFixture::safe_source_ids`).
  - Trains Workers at the RC up to the starting population cap of 10, sending each to the safe source of the scarcest resource.
  - Excavates whenever affordable, builds the L3 Tap and then Labs.
  - Once the first Lab is down, places two Gun Turrets inside each Gate.
  - Every purchase goes through `apply_player_command`. Nothing is injected.
- [ ] `research_greedy_wins_in_window`: Labs fill every completed slot, and digging continues. Assert Victory, and `2_280.0 <= t <= 2_700.0`.
- [ ] `three_lab_casual_reaches_late_waves`:
  - Stop at 3 Labs on L3.
  - Then make one defensive purchase per 100 s wave interval, cycling the Gates. Buy a Crystal Lance if it is unlocked and affordable, else a Flame Tower if it is unlocked and affordable, else a Gun Turret.
  - Run to Result or wave 25.
  - Assert:
    - the session is Playing on the tick wave 16 launches;
    - there are exactly three completed Labs, all on L3, read through `completed_rooms()` the way `underground_journey` reads them;
    - every scheduled purchase returned `Ok`;
    - repair restored HP at least once, and no repair builder's cell ever left `starting_wall_interior()`;
    - Scrap never stayed above 10,000 for 60 continuous seconds.
- [ ] Both tests print a timeline every 10 simulated seconds with `--nocapture`. It logs:
  - the wave and research %;
  - the Scrap stock;
  - Scrap gathered (the drop in deposits' `remaining`);
  - Scrap spent on purchases (the costs of `Ok` commands);
  - Scrap spent on repair (HP restored ÷ `repair_hp_per_scrap`);
  - each Gate's HP, lost Gates and repair builder cells.
- [ ] Set RC `max_health` to 3,000 and `RESEARCH_TARGET_POINTS` to 32,000. Run `cargo test -p grus-sim --release --locked --test match_pacing -- --ignored --nocapture`. Tune levers in the spec's order and re-run until both pass. Record each run's lever values and results for the PR description. If repair drains gatherers (economy stalls during waves), switch repair staffing to idle-only and record that decision.
- [ ] `survival_balance.rs`: re-run with automatic repair, and set `SURVIVAL_DEADLINE_WAVE` and `FINAL_WAVE` to the measured outcome while keeping "falls without player input". Add the RC check: the first `CombatEvent` that hits the RC comes at least 45 s before Defeat.
- [ ] Update the catalogue regression tests (`catalog/tests.rs`) and any research or unlock tests that pinned 800 HP or 24,000 points.
- [ ] `underground_journey` must stay green unchanged. L1–L3 are not tuning levers.
- [ ] `.github/workflows/ci.yml` survival-balance job: run `--test survival_balance --test match_pacing` in the same release step.

## D. HUD clarity

- [ ] Bridge:
  - Add `fn reject_text(RejectReason) -> &'static str`, an exhaustive match in plain words. Examples: InsufficientResources "not enough resources"; Occupied "something is in the way"; Unexplored "you haven't explored there"; PopulationFull "population is full — build a Bunkhouse or Shelter".
  - Add a camel-case `display_name` helper.
  - Add `format_placement_reject(world, kind, anchor, reason)`, shared by `placement_preview` (new `reject_text` field) and the placement command result (around lines 2530–2572). It names a blocking building only when `building_hidden_from_local_player` is false.
  - Change `format_command_result` and `drain_route_reject_feedback` to the spec's prefixes.
  - Update the Rust tests at about lines 3897, 3925, 3938, 4022, 4067, 4488, 4835 and 5182.
  - Add tests that every `RejectReason`'s `reject_text` contains no `CamelCase` identifier, and that a fog-hidden blocker is not named.
- [ ] `action_tile.tscn` and `frostline_hud.gd` `_build_common_tiles`:
  - Add the ~18 px `Name` strip at the top.
  - Centre the icon vertically between the strip and the 24 px `Cost` band (`icon_max_width` 28).
  - Fill `Name` for the build tiles and the `TrainGrid` tiles.
  - Tiles stay 86×72.
- [ ] `frostline_theme.tres`: give `TooltipPanel/styles/panel` its own `StyleBoxFlat` (12 px content margins).
- [ ] `main.tscn` `HUD/CommandStatus`: add a dark `StyleBoxFlat` `normal` style, keep the left and bottom anchoring, the 24 px height and the outline, and let the width follow the text, up to 504 px.
- [ ] `battlefield_controller.gd`:
  - Rebuild `PlacementPreview` as a Node3D. Its `Footprint` `MeshInstance3D` sits at y = 0.02 with the existing `material_override` tints, and `_preview_box` points at it.
  - Add the sprite and the ring: a `ShaderMaterial` dashed footprint-offset boundary on a `QuadMesh` (`FACE_Y`), `range` cells from the nearest footprint edge or corner, plus a `Label3D` "Range N".
  - Show the ghost on `_on_build_pressed`.
  - Use `reject_text` on the click path.
  - Use display names in the queued, armed and "Placing X: …" strings.
  - Cache building range and footprint rows.
- [ ] `building_view.gd`: extract the static `layout_painted_sprite(sprite, width, depth, pitch)` and `sprite_pitch_degrees(viewport)`. The instance path calls them, and its behaviour does not change.
- [ ] `frostline_hud.gd` research card: while `eta_seconds >= 5400` show "N% · R.R points/s". `smoke_helpers.research_label_eta_seconds` returns -1 in that state.
- [ ] Smoke updates. Change exact strings to the new words; keep `begins_with` checks on the new prefixes.
  - Ghost node (`PlacementPreview` is no longer a `MeshInstance3D`):
    - `reset_test.gd:314`, `combat_lifecycle_smoke_test.gd:2392`, and `economy_smoke_test.gd:1407, 1696, 1906` (with their `material_override` reads at 1720, 1944 and 1966) now read `PlacementPreview/Footprint`.
    - `smoke_test.gd:1624, 1697, 1716` keep `_preview_box`.
    - `smoke_test.gd:7240–7266` expects the footprint's new y of 0.02 instead of 0.2.
  - `smoke_test.gd:2870–2920` `_assert_command_status_above_selection`: replace the exact `size == (504, 24)` pin with checks on left and bottom position, a 24 px height, a width between the shaped text width and 504, and an outline of at least 3. Also assert the plate stylebox.
  - `smoke_test.gd:5340–5367` synthetic research probes: pass `rate_per_second` in each probe dict, expect the rate text for ETAs of 5,400 s or more, and keep the ETA text below that. Add probes at exactly 5,399 s (ETA text) and 5,400 s (rate text). Also update `10279–10310` and `combat_lifecycle_smoke_test.gd:899–935`.
  - `smoke_test.gd:5458–5465` restored live card: at Start the ETA is far above 5,400 s, so assert the live rate text instead of `"ETA "`.
  - Status strings:
    - `combat_lifecycle_smoke_test.gd` lines 879–965 and 2496–2499;
    - `defenses_smoke_test.gd` lines 684 and 690;
    - `economy_smoke_test.gd` lines 1553, 1561, 1975, 2875–2973 and 2895;
    - `smoke_test.gd` lines 8754, 9841, 9927, 10049, 10466, 10644 and 10687;
    - `underground_smoke_test.gd` line 567.
  - `smoke_test.gd`:
    - tile assertions at lines 2108–2178: `Name` equals the display name and fits the tile, the icon rect overlaps neither `Name` nor `Cost`, and `icon_max_width >= 28`. Check the train tiles too.
    - menu layout at lines 2236+ (unchanged geometry);
    - the tooltip theme (a `StyleBoxFlat` with content margins of 12 or more);
    - a ghost leg: arm a Gun Turret, and assert the sprite texture path, the ring radius of 8, the valid and blocked tints, and the hidden state after Esc.

## E. Sound variety, position, mix and music

- [ ] `combat_fx.gd` `_ready`:
  - Set `loop` on the inner `AudioStreamOggVorbis` first (this replaces the line-84 cast).
  - Then wrap combat one-shots in `AudioStreamRandomizer` (`random_pitch = 1.06`, `random_volume_offset_db = 1.5`).
- [ ] `combat_fx.gd` playback:
  - `_players[cue_id]` becomes an Array of single-voice players: `max_polyphony` voices (2) for combat cues, one for every other row. `play_cue` keeps the per-cue throttle and takes the voices in turn.
  - Change the signature to `play_cue(cue_id, at := Vector2.INF)`. Each `play()` sets only the chosen voice's `volume_db`, from `CUES` plus `distance_db(at)`.
  - Add `listener_focus`, `listener_radius`, a pure `distance_db(at)` and `FAR_DB = -12.0`.
  - Add the `prep_theme` and `wave_theme` rows (loop, no throttle, one voice).
  - `clear_all`, `stop_and_drain` and `_exit_tree` walk every voice.
- [ ] `combat_fx.gd` music:
  - `set_music(phase, wave)` drives an explicit `_music_target`. A 1.5 s fade starts only when the target changes.
  - Fade and duck are separate tweens, both `set_ignore_time_scale(true)`. A fade kills any duck. `play_cue("wave_horn")` ducks by 10 dB for the horn's length.
  - Paused pauses the fade tween along with the tracks. Resume plays both.
  - A target of none (Result, Start, Intro) kills both tweens and stops both tracks at once.
  - `clear_all` and `stop_and_drain` kill both tweens, restore every voice's table `volume_db` and clear `_music_target`.
- [ ] Measure loudness. For each cue file, run `ffmpeg -nostats -i <file> -af ebur128 -f null -` and set `volume_db = tier target − file LUFS` using the spec's tiers. Record the measured LUFS and final `volume_db` in `godot/assets/audio/README.md`, replacing "In-game levels are for HPA-1108".
- [ ] `battlefield_controller.gd`:
  - Pass the event's `Vector2(x, y)` to combat cues.
  - Extract `_camera_focus()` from `_clamp_camera_to_map`, and set `_fx.listener_focus` and `_fx.listener_radius` each frame.
  - Cache the wave number from `wave_snapshot`, and call `_fx.set_music(_wind_phase(), wave)` beside `set_wind_phase` in `_process`.
- [ ] Smokes:
  - `combat_lifecycle_smoke_test.gd`:
    - `_players.size()` counts logical cues and becomes 20, with `EXPECTED_CUE_STREAMS` gaining both music rows (loop true). Each combat cue has 2 voices and every other row 1.
    - Stream checks read each cue's first voice, and `stream.get_stream(0)` for randomized rows. Assert that every combat one-shot is an `AudioStreamRandomizer` with `random_pitch > 1.0`.
    - Assert `distance_db(focus) == 0`, `distance_db(far gate) < distance_db(on-screen point)`, and `distance_db(map corner) >= FAR_DB`.
    - Per-voice gain: play one combat cue near the focus, wait past the 150 ms throttle but not past the end of the sound, then play it again far away. The first voice keeps its near `volume_db`, and the second has the far one.
    - After a duck and a `clear_all`, every player is back at its table `volume_db`.
    - Music during the journey:
      - the prep theme plays in Playing before wave 1;
      - after wave 1 the smoke waits out the real-time 1.5 s fade, then the wave theme plays and the prep theme has stopped;
      - repeated `set_music` calls during the fade do not restart it;
      - the track is paused in Paused;
      - nothing plays on Result, or after restart until START.
    - Music interruptions:
      - Pause halfway through the prep-to-wave fade: the wave theme stays stopped until Resume, then starts.
      - Result halfway through a fade: both tracks stop at once, and the wave theme never starts.
      - `reset_fixture` and `start_match` in the same frame: the prep theme plays.
  - `smoke_test.gd` START leg: the prep theme starts after the intro closes and not during the intro.
  - `shutdown_quit_test.gd`: re-run unchanged. The drain covers every voice.

## F. Painted Walls, Gates, lost Gates and ruins

- [ ] `building_view.gd`:
  - Remove `MODELS` and the GLB branch.
  - Add the static `painted_texture_path(kind, shape)` and `set_wall_shape(shape)`.
  - The finished sprite and an unfinished site's `RiseSprite` both use the shape texture. `set_wall_shape` swaps textures in place and re-runs the rise clip and the health-bar seat, without replacing `Model`.
  - The health bar uses the sprite path.
- [ ] `battlefield_controller.gd` `_index_views`: keep a signature of the live Wall/Gate view nodes (count plus sum of `get_instance_id()`), and clear it in `_clear_reset_state()`. When it changes, compute shapes with the spec's neighbour rule and call `set_wall_shape`. Add a focused GDScript unit check of the rule (straight run, corner, T-junction, lone wall, E/W and N/S Gates) in the main smoke, plus a restart check: after `restart_match`, the ring's vertical walls and corners have their shapes again.
- [ ] Add `godot/scripts/lost_gates.gd` as a `LostGates` node in `godot/scenes/battlefield.tscn` beside `Ruins` and `FogOfWar`. Each frame it reconciles `GrusBridge.lost_gate_cells()` into one `gate_destroyed.png` sprite per cell. Add the bridge `#[func] lost_gate_cells()` with a Rust unit test.
- [ ] `ruins.gd`: use the three ruin PNG sprites at 4×4 through `layout_painted_sprite`, delete the `ruin.scale = Vector3(cells.x, 1.0, cells.y)` line, and keep one child per rect and the same cycle order.
- [ ] Delete `godot/assets/structures/{wall.glb,gate.glb,structure_albedo.png}` and `godot/assets/winter/{collapsed_building,wrecked_vehicle,frozen_debris}.glb` (with their `.dvc` and `.import` files) once `grep` finds no references. Update `godot/assets/structures/README.md`.
- [ ] Smokes:
  - `smoke_helpers.gd` `building_model_error` (lines 799–891): every kind is painted, and the expected sprite comes from `BuildingView.painted_texture_path(kind, view shape)`, not `kind.to_snake_case()`. Unfinished Wall/Gate sites need `SiteSprite` + `RiseSprite`.
  - `smoke_test.gd`:
    - import checks at lines 5797–5810 and 5969–5976 become `_assert_painted_import` for the nine new PNGs;
    - delete `_assert_gate_corridor`, `_assert_wall_gate_contact` and `_assert_wall_gate_run`;
    - keep the `SMOKE_STRUCTURE_AUDIT source_bytes=editor` line, which CI greps;
    - lines 6407–6437, the HPA-1206 Wall/Gate probe, today forbid a `RiseSprite` and a fading site. Replace it with checks that:
      - unfinished Walls and Gates show `SiteSprite` + `RiseSprite` with the shape texture;
      - a mid-rise `set_wall_shape("vertical")` keeps the same `Model` and the rise clip;
      - completion shows the painted sprite and cleans up the fading site;
    - the ruin checks at lines 5684–5720 assert one `Sprite3D` per rect with a ruin texture, a quad width of `cells.x` and node scale 1.
  - `economy_smoke_test.gd` `_overlay_is`: Wall/Gate sprites are WHITE.
  - `wave_smoke_test.gd` `_painted_unit_occlusion_error`: put the behind probe on the north cell edge and set the overlap threshold to what the 488 px art really covers. It must still assert depth order both ways. Do not stretch the art to pass.
  - `combat_lifecycle_smoke_test.gd` at Defeat: at least one lost Gate exists, and every `lost_gate_cells()` entry has exactly one `gate_destroyed` sprite at its cell.

## G. Docs

- [ ] Update `README.md`:
  - the new research target and RC HP;
  - repair (staffing, builders confined to the city interior, rate, cost);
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
  - the casual run is Playing at wave 16's launch with exactly three L3 Labs, and every scheduled purchase returned `Ok`;
  - the timelines show Gates repaired (HP rising with repair Scrap spent), with no repair builder outside the city interior.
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
    - Board A pin 1: tile names, with the icon clear of name and cost. Pin 2: the tooltip's last line is inside its frame with padding. Pin 3: the dark plate with plain words.
    - Board B pin 1: Defense tile names. Pin 2: the sprite ghost on its footprint. Pin 3: the dashed ring reaching 8 cells, with a "Range 8" chip. Pin 4: the plate. Pin 5: "points/s".
- [ ] **Screenshot check, world art:** capture at default zoom and 1920×1080:
  - the North Gate run;
  - a ring corner;
  - the west (vertical) Gate;
  - a ruin cluster;
  - the city interior at Start;
  - one lost Gate (combat lifecycle journey, Defeat frame);
  - the ring after a restart.

  Inspect them via MCP and confirm:
  - painted seamless walls with no checkered film strip;
  - correct horizontal, vertical and corner tiles, including after a restart;
  - a gatehouse on each Gate;
  - an obvious broken-Gate sprite;
  - textured 4×4 ruins;
  - no black fog inside the ring.
- [ ] **PR record:** the PR description lists the tuning runs (lever values and measured times), every command run with its result, CI links, and the capture-to-board verdicts.
