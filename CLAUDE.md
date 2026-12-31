# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

Grus is a 2.5D real-time strategy game: a Rust/Bevy ECS simulation driving a Godot 4 presentation layer via godot-bevy GDExtension. `README.md` is the authoritative feature/baseline record (fixture contents, controls, benchmark numbers); this file covers how to work in the repo.

## Toolchain pins

Everything is pinned exactly and CI builds `--locked`: Rust **1.95.0** (`rust-toolchain.toml`), Godot **4.7.2**, `bevy =0.19.1`, `godot =0.5.5`, `godot-bevy =0.12.0`, `pathfinding =4.16.0`. Edition 2024. Bump versions only deliberately — `bevy`/`godot`/`godot-bevy` are `=`-pinned because the bridge depends on version-specific behavior (see "Interpolation" below).

## DVC assets

Use [uv](https://docs.astral.sh/uv/getting-started/installation/) to create a
Python 3.12 environment outside the checkout. From the repository root, run
these commands once to install the same DVC dependencies as CI.

```bash
uv venv --python 3.12 "$HOME/.venvs/grus-dvc"
source "$HOME/.venvs/grus-dvc/bin/activate"
uv pip install -r requirements-dvc.txt
```

In new shells, repeat the activation step. Rerun the install command when
`requirements-dvc.txt` changes. Rust-only checks can run without assets.
Restore assets before Godot import, export or gameplay tests. Documentation
images also need local restoration. The E2E job restores and caches only
`godot/assets`. Local commands below restore all assets, including source art
and documentation.

To change DVC dependencies, edit `requirements-dvc.in` and regenerate
`requirements-dvc.txt` with the uv command in its header. Commit both files.

In Codex Cloud, set `DVC_SITE_CACHE_DIR` to a private writable directory
outside the checkout if `/var/tmp` is read-only. If the HTTPS proxy uses
the Linux system trust store, set `HTTPLIB2_CA_CERTS=/etc/ssl/certs/ca-certificates.crt`.

**Fresh clone or clean runner.** Run `dvc checkout` and check that
`dvc status --json` returns `{}`. If checkout fails or objects are missing,
configure access, run `dvc pull -j 4` and check status again.

**Existing checkout.** Run `dvc status` before restoring or switching revisions.
Git cannot see edits to DVC-managed files. Preserve intentional edits outside
the checkout or record them with `dvc add` before restoring. Never automate a
forced checkout or restore assets on every build.

**Drive uploads.** Use a Desktop OAuth client with the Drive API enabled and
an account with access to the Grus folder. Supply the two values through
local shell variables, then authorize in the browser on the first transfer.

```bash
dvc remote modify --local gdrive_storage gdrive_client_id "$GDRIVE_CLIENT_ID"
dvc remote modify --local gdrive_storage gdrive_client_secret "$GDRIVE_CLIENT_SECRET"
```

Keep keys and tokens outside the repo and protect the ignored
`.dvc/config.local`. Never commit credentials or put them in `.dvc/config`.
CI uses a Viewer service account. Store its raw JSON in the GitHub Actions
secret `GDRIVE_CREDENTIALS_DATA`. Only the fallback download step receives
the secret. Fork PRs without it need a complete cache.

**Headless downloads.** In a clean read-only checkout, give the service
account Viewer access to the Grus folder. Inject its raw JSON from a secret
store into the pull step only. For example, in a Bash session with
`GRUS_GDRIVE_SA_JSON` already set, use the following commands.

```bash
dvc remote modify --local gdrive_storage gdrive_use_service_account true
GDRIVE_NON_INTERACTIVE=1 GDRIVE_CREDENTIALS_DATA="$GRUS_GDRIVE_SA_JSON" dvc pull -j 4
dvc status --json  # expect {}
```

Run `dvc remote modify --local --unset gdrive_storage gdrive_use_service_account`
before switching that checkout back to a developer account.

**Updating assets.** Use `dvc add <file>` for each Godot binary or
`dvc add <directory>` for an existing binary-only directory target. Keep
`.import`, `.uid`, `.tscn`, `.tres`, scripts and licenses in Git. Review
the staged pointers and ignore rules because DVC autostaging is enabled.
Run `dvc push -j 4` successfully before pushing the Git commit with those
pointers. Local `dvc gc -w` prunes unused cache entries. Never automate
remote garbage collection (`dvc gc --cloud`). Older commits need those objects.

## Build, run, verify

```bash
just run    # build, stage + re-sign the library, import assets, launch; extra args go to Godot
```

Manual equivalent:

```bash
cargo build -p grus-godot
mkdir -p godot/bin
cp target/debug/libgrus_godot.dylib godot/bin/libgrus_godot.dylib   # macOS
codesign --force --sign - godot/bin/libgrus_godot.dylib             # macOS
cp target/debug/libgrus_godot.so    godot/bin/libgrus_godot.so      # Linux/CI
godot --headless --path godot --import
godot --path godot
```

**Re-copy the library into `godot/bin/` after every rebuild.** A stale binary fails at startup with a misleading error (e.g. a false duplicate-`UnitId` panic), not silently. Always run `--import` before launching: it registers the GDExtension on a clean clone (writes `godot/.godot/extension_list.cfg`) and imports assets, and an existing extension list does not mean `godot/.godot/imported` is populated (missing fonts/textures otherwise). macOS gotcha: overwriting the staged dylib can invalidate its ad-hoc code signature (`cs_mtime != mtime`) — the kernel SIGKILLs Godot instantly with no output; re-sign after copying with `codesign --force --sign - godot/bin/libgrus_godot.dylib`.

Lint and tests (mirror CI, which uses `--locked` everywhere):

```bash
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo clippy -p grus-godot --all-targets --features e2e -- -D warnings
cargo test --workspace

# single test / module
cargo test -p grus-sim barracks_trains            # by name substring
cargo test -p grus-sim --test system_order          # one integration target
cargo test -p grus-sim economy::tests               # one inline module

# coverage gate (90% lines on grus-sim gameplay code; `tests.rs` files excluded)
cargo llvm-cov -p grus-sim --all-targets --fail-under-lines 90 --locked --ignore-filename-regex 'tests\.rs$'

cargo test -p grus-sim --release --locked --test survival_balance --test match_pacing -- --ignored --nocapture

# e2e-feature unit tests mutate process-global env vars — must be serialized
cargo test -p grus-godot --lib --features e2e --locked -- --test-threads=1
```

Godot headless smokes (each is a real end-to-end contract, not a stub):

```bash
godot --headless --path godot res://scenes/i18n_smoke_test.tscn      # HPA-751 every screen in en/ja/zh_TW; fails on untranslated or cut-off text and unnamed pictures
godot --headless --path godot res://scenes/smoke_test.tscn           # input/selection/move/HUD/cadence + fog/minimap scout leg + Start screen, story intro, research track, Esc order, orders/enemy selection
godot --headless --path godot res://scenes/reset_test.tscn           # fixture reset → 4 units / 397 buildings / 30 resources
godot --headless --path godot res://scenes/economy_smoke_test.tscn   # full HPA-471 economy loop at 20x sim speed + Coal Furnace/Depot hover cards and heat popup icons
godot --headless --path godot res://scenes/combat_lifecycle_smoke_test.tscn   # HPA-472 combat/session lifecycle at 20x + HPA-188 research boundary leg + Restart from Pause + staged Guard body clicks
godot --headless --path godot res://scenes/wave_smoke_test.tscn      # HPA-449 wave medal, 130 px edge glows and presentation; extends the combat lifecycle journey
godot --headless --path godot res://scenes/defenses_smoke_test.tscn  # HPA-450 wall/gate/turret defense journey + automatic inner Gate rebuild leg
godot --headless --path godot res://scenes/underground_smoke_test.tscn # HPA-288 paid L3/Gather, screen isolation, focused Tab/Esc, pause/restart, room locks, cold Lab + Tap, nine-level scroll
```

The `bevy_e2e` out-of-process test needs an exported build: `godot --headless --path godot --export-debug "Linux x86_64" ../build/Grus.x86_64`, then `GRUS_E2E_BINARY=<path> cargo test -p grus-godot --features e2e --test e2e_boot --locked -- --test-threads=1`. Without `GRUS_E2E_BINARY` it skips loudly instead of running. The e2e selector surface is inert unless `BEVY_E2E=1`.

## Architecture

**`crates/grus-sim`** — authoritative gameplay, no Godot and no Bevy plugins/schedules. It exposes plain exclusive functions over a bare `World`:

```rust
apply_player_command(&mut world, &mut map, cmd) -> CommandResult
step_tick(&mut world, &mut map, seconds)  // canonical tick: waves → underground → heat → combat → movement → economy → construction (+ whole-second worker sweep) → production → research → visibility
step_waves(&mut world, &mut map, seconds)
step_underground(&mut world, seconds)
step_combat(&mut world, &mut map, seconds)
step_movement(&mut world, &map, seconds)
step_economy(&mut world, &mut map, seconds)
step_construction(&mut world, &map, seconds)
step_production(&mut world, &mut map, seconds)
step_heat(&mut world, seconds)
step_research(&mut world, seconds)
refresh_visibility(&mut world, &map)
```

This is deliberate: sim tests build `World::new()` + `seed_skirmish` (the bare base) or `seed_survival` (bare base + completed starting wall) and call the steps directly, with no app, no schedule, and no engine. Keep new gameplay in this shape. `step_tick` (`src/tick.rs`) is the single source of runtime tick order — the bridge runs nothing else; the individual `step_*` functions exist for tests that deliberately stop mid-tick.

Modules: `catalog` (the single source of costs, build/train seconds, footprints, unlocks, population, speeds, gather rates, `is_dropoff`, `ResourceKind::ALL`, the reinforcement step table behind `health_at_step`/`reinforcement_cost` — change balance here, nowhere else), `commands` (ownership validation, `RejectReason`, spawning, player soldier 2-cell resting spacing and Gate target handling), `economy` (worker tasks, gather/carry/deposit, drop-off routing, crowded-deposit move-on with silent full idle), `buildings` (worker-independent placement validation, automatic staffing of up to four idle/gathering workers, construction, `step_worker_sweep` for automatic lost city Gate rebuilds with `RebuiltGate` and repairs, `spawn_building` gives Team-1 Walls/Gates the current reinforcement step's health, completion grants), `production` (FIFO queues, surface + Shelter pop cap, spawn clearance, rally), `underground` (one `Underground` resource: paid excavation, four slots/level, independent room timers and fractional resource credit), `movement` (A* + separation), `map` (`GridMap`, `GridPos`, `Footprint`), `heat` (per-tick surface supply/demand from completed Team-1 buildings plus depth-scaled Geothermal Taps, pooled Coal-furnace burn, the `surface_efficiency` accessor), `research` (Team-1's monotonic point total toward Victory — the heat-scaled surface + cold-independent Lab `research_rate`, `step_research`, `add_research` and the `building_unlocked`/`unlock_points` threshold helpers), `reinforcement` (one `Reinforcement { step }` resource, missing = step 0; `Reinforce`: Team-1 gate → past-the-last gate → one atomic `try_spend` → rescale every Team-1 Wall/Gate in place with damage keeping its share), `tick` (the canonical `step_tick` order), `fixture` (authored skirmish + benchmark seeds — the `TeamStart` table and `RUINS` table are the only layout coordinate sources; `seed_skirmish` is the bare base, `seed_survival` adds the completed 100×100 starting wall (397 buildings: 392 Walls, 4 entry-facing Gates, 1 RC) via the shared `seed_wall_ring`, and the benchmark fortress derives its own interior keeping its 146-building census; `clear_match_world` removes `Reinforcement`), `ids`.

**`crates/grus-godot`** — the GDExtension. `build_app` (`#[bevy_app]`) registers the godot-bevy plugins, sets `Time::<Fixed>` to `SIM_STEP_SECONDS` (0.05 → 20 Hz), and chains `FixedUpdate` in a fixed order:

```
apply_pending_commands → advance_sim → drain_route_reject_feedback → stage_combat_events
```

Order is a contract, not an accident. `advance_sim` reads `Time<Fixed>` and runs grus-sim's `step_tick` — waves → underground → heat → combat → movement → economy → construction → production → research → visibility — inside one scoped `GridMap` resource borrow: waves launch after commands and before combat/movement so a new alien can acquire a target in the launch tick; underground completion precedes heat, so a just-completed Tap supplies this tick and a Lab contributes later in this tick; heat computed at the top of the tick scales that same tick's completed-turret cooldowns, production progress and research gain; arrival is visible to economy/construction in the same tick; construction completion (population cap, producer queues) feeds production; production runs after movement so a completed unit's rally route is planned against post-movement occupancy and marches next tick; and research runs after combat so a lethal hit on the Research Center settles Defeat before the same tick's passive gain could reach the target. The closing visibility refresh is what presentation and the next tick's command validation consume. `crates/grus-sim/tests/system_order.rs` calls `step_tick` itself, so reordering the canonical tick fails those tests.

**`godot/`** — presentation and input only. Two autoloads: `BevyAppSingleton` (godot-bevy's app host) and `GrusBridge` (`GrusBridgeNode`, all `#[func]`s). GDScript never touches gameplay state directly; it issues commands (`move_units`, `stop_units`, `gather`, `attack_units`, `attack_move_units`, `place_building`, `resume_construction`, `enqueue_unit`, `set_rally`, `analyze`, `excavate`, `reinforce`, `build_room`, `start_match`, `set_paused`, `restart_match`, `reset_fixture`, `reset_benchmark_fixture`, `set_sim_speed`) and reads typed snapshots (`economy_snapshot`, `building_snapshot`, `unit_task_snapshot`, `placement_preview`, `catalogue_snapshot`, `wave_snapshot`, `research_snapshot`, `underground_snapshot`, `reinforcement_snapshot`, `unit_stats_snapshot`, `session_snapshot`, `visibility_snapshot`, `obstacle_rects`, `command_feedback*`, `last_reject_code`). Gameplay data flows one way, Bevy → Godot.

### HUD

The HUD is picture-first ([HPA-868 spec](docs/superpowers/specs/2026-12-23-hpa-868-picture-first-hud-design.md)).

- `battlefield_controller.gd` owns selection, session state and every command, and hands each snapshot to the HUD. `frostline_hud.gd` (on the `HUD` CanvasLayer) is only a thin facade that forwards it.
- Views and shared widgets live in `godot/scripts/hud/` (view scenes in `godot/scenes/hud/`), colours and StyleBoxes in `hud_style.gd`. Views take snapshots and emit signals or expose Buttons; they never issue commands or read live data from the bridge (catalogue facts arrive once). `minimap.gd` is the older exception that reads the bridge itself.
- Names show only on hover, through `set_hover_name`, which also sets `accessibility_name`. A new icon needs a hover name, with its row in all three languages.
- Red means can't afford or refused. Don't add it for anything else; the existing exceptions are danger (quit/cancel, enemies, low health, the Research Center under attack).
- The Defense tray's round Wall button (a `RoundButton` + `Chip`, like Analyze; visible only while the Defense tab is open; hover name "Reinforce Walls and Gates" in all three languages, chip: "Scrap") buys the city-wide reinforcement step (ring fills `level/max_level`, badge = step; price chip while a step remains — grey disc + red price when short but still clickable so the refusal names the missing Scrap; full green ring and passive after the last step); it joins the tray's double-click guard (`is_menu_click_target`, so a double-click never buys two steps) and sits with its price chip inside the tray's covered area (`covers`/`reinforce_rects`, so the placement hint is suppressed while the pointer is over them, moves its pill off them when it can, and hides only a piece that still overlaps); its hover page lists each kind's `now → next` health (`now` alone after the last step), an open page or Wall/Gate card redraws when the snapshot changes (`refresh_reinforcement`), and the cards override their health with the live value from the same snapshot.
- Bridge data added for it: `wave_snapshot().next_roster` (`[{kind, count}]`, weakest first, from the launch's own function), `unit_stats_snapshot(unit_id)` (`{kind, team_id, health, max_health, damage}`, empty unless visible), room `output {kind, amount}` on `catalogue_snapshot().underground.rooms[*]` (first level) and every `underground_snapshot()` slot (real level), plus optional `coal_per_second` on `CoalFurnace` and `dropoff_resources` (`["Food", "Scrap", "Coal"]`) on `is_dropoff` buildings (`Depot`, `ResearchCenter`); `reinforcement_snapshot()` is `{level, max_level, cost, health}` with `cost` the four-field cost row (empty after the last step) and `health` `{"Wall": {now[, next]}, "Gate": {now[, next]}}` (`next` absent after the last), while `catalogue_snapshot()` keeps step-0 health.
- Start, Pause and Result own the screen (no camera on Pause) and Tab works only while Playing. Esc does one thing: confirmation (on Start, the controls sheet or language list) → resume → close underground → cancel placement → disarm order → back from a build tab → pause.
- The queue and Rally are hidden while a build tab is open. Stocks from 10,000 show compact (`12.3k`).

### Underground controls and data

Tab toggles the full-screen underground (`underground_cutaway.gd`) in `_input`, including with a focused Button; Esc in that same handler closes it and marks the event handled (no pause), as do the city button and a minimap click. Opening cancels placement and the armed order; while open the city takes no camera input, control groups, Q/E or orders, the sim keeps running and Pause lays over it. Excavate is global, with no selected Research Center ID. The view keeps the armed room: a card is locked until the shaft reaches its minimum level (a shallower slot then reads `Lab requires L3`), and an eligible empty slot emits `room_requested`, which the controller turns into `build_room`; no selected-level state or popup. Purchases are disabled outside Playing, and Rust remains the final validator.

`catalogue_snapshot().underground` is static room tuning (`slots`, `room_kinds`, `rooms`); `underground_snapshot()` is read when the tick or phase changes (depth badge, open screen) and carries depth, dig target/progress/remaining, Rust-priced next cost/time and level rows — the same read (`_refresh_tick_snapshots`) also refreshes `reinforcement_snapshot()`. Levels are **1-based**, slot array/command indices **0-based 0..3**. Six catalogue choices: Shelter (+10 cap), Greenhouse (+0.5 Food/s), Coal Vein (+0.4 Coal/s, L2), Tap (+15 heat at L3, +5/deeper level, no burn), Lab (+1.35 research/s, L3), Deep Mine (+0.4 Scrap/s, L4). L1–L5 dig prices (Scrap/Coal/time): 100/50/30, 160/80/45, 256/128/60, 410/205/75, 655/328/90. `catalog::excavation_cost_and_seconds` owns rounded `100 × 1.6^(n−1)` Scrap, ceil-half Coal and `30 + 15 × (n−1)` seconds with saturation. Never copy this formula into GDScript. Room prices/timers and the full table are in `README.md`/`catalog.rs`.

Underground needs no workers or cold/fuel modifier. Credit only resource rooms complete at tick entry, then advance paid dig/room timers; nonperiodic benefits apply later the same canonical tick. Start/Paused/Result or a missing living core freeze progress/output. Restart/fixture/benchmark teardown explicitly removes and reseeds `Underground`; no stale depth, slots or remainders survive. The independent Rust `underground_journey` integration test proves Gather-funded L3 Tap+Lab at 179.65 simulated seconds (120.35 s prep margin); the real-input Godot smoke adds a paid cold-base Lab check and keeps the shared 300-s prep guard.

### Non-obvious invariants

- **Numeric reject/blocked codes are `RejectReason` declaration order** (`last_reject_code`, snapshot fields; `-1` = none). GDScript smokes assert those integers and `hud/refusal_toast.gd`/`hud/queue_view.gd` match on them, so reordering or inserting a variant mid-enum silently changes the wire contract — append instead, and update the smokes when you don't.
- **Interpolation is hand-rolled.** godot-bevy 0.12 pins `Time<Fixed>::overstep_fraction()` to 0 and syncs transforms once per tick, so `sync_interpolated_unit_transforms` writes each unit view's `Node3D` transform directly every `Update` using `Engine::get_physics_interpolation_fraction()`. Don't route unit positions through `GodotTransformSyncPlugin` expecting smoothing.
- **Coordinates:** sim is a flat 2D plane (`Vec2 { x, y }`); Godot is 3D with sim `y` → world `z`, `y = 0`.
- **Occupancy** mutates only through `GridMap::set_blocked`. The map revision changes only when walkability actually changes; active `MoveOrder`s replan once on a newer revision rather than pathing every tick, and `last_failed_replan` suppresses re-running A* toward a known-unreachable goal until the map changes again.
- **Layout coordinates are single-sourced:** `MapFixture::team_starts()` returns the `TeamStart` table (Research Center anchor, 4 worker cells, Barracks/Depot anchors, `safe_sources: [ResourceId; 6]` per team) and `fixture::RUINS` is the only static-blocker table — `battlefield()` applies it through `set_blocked_rect`, `GrusBridge.obstacle_rects()` exposes the same inclusive rectangles, and `ruins.gd` builds one painted ruin `Sprite3D` per inclusive rectangle (cycling the three ruin PNGs, sized to the rect with node scale 1). Never copy ruin or start coordinates into tests, `.tscn`, or GDScript — read the table or the live views. Team 1's start is the central city (RC center = map midpoint); team membership and safe-source ids come from the table, never from an `x < 128` style side test.
- **Two reset modes, do not mix:** `reset_fixture` reseeds the 4-unit/397-building/30-resource survival fixture via `seed_survival` (bare `seed_skirmish` + completed 100×100 starting wall: 392 Walls, 4 entry-facing midpoint Gates, 1 RC) (runtime + smokes) and resets `WaveState`; `reset_benchmark_fixture` reseeds the bare `seed_skirmish` base plus its own 146-building fortress workload, 50 human defenders plus 150 actual aliens through the shared wave spawn/AttackMove path, keeps one Research Center and inserts **no `MatchSession`** (a missing session reads as Playing), and is used only by `benchmark_200.tscn`. The mirrored seed / `GRUS_MIRRORED_START` launch mode was removed in HPA-445. Entry-lane aliens take fallback orders against ring segments while the wall is sealed and retarget through a breach gap on the next scheduled wave retry; at Start the walled city (interior and ring, deposit 14 and the other inner deposits included) is Explored, the Gate/wall vision band makes deposits 20/21 and the Gates Visible, the Research Center and Workers are Visible from their own vision, while beyond those initial vision bands exterior deposits 23/29 and the entry anchors stay Unexplored.
- **Sim speed** is `Engine.time_scale` (godot-bevy's fixed driver derives its delta from `_physics_process`), not `Time<Virtual>` alone — `set_sim_speed` writes both; the economy smoke runs at 20×.
- **The story intro plays after START, only in the launched game:** `battlefield_controller.gd` sets `intro_on_start` when `main.tscn` is the current scene and `BEVY_E2E` is unset; START then plays the intro and `start_match()` runs when it closes (end, SKIP or Esc), never on a quit. Smoke and benchmark scenes instance `main.tscn` as a child, so START begins the match at once there; the main smoke turns `intro_on_start` on for its own START leg and opens the intro through STORY elsewhere. STORY replays it and lands back on Start.
- `setup_fixture` is guarded on `UnitIndex` already existing, so a bridge reset before the first fixed tick does not double-seed.

## Languages

**New player-facing text needs all three languages (English, Japanese, Traditional Chinese) in the same PR.** `godot/i18n/strings.csv` holds every text with the English wording as the key (`?context` disambiguates). Literal `text` in scenes is translated by Godot; scripts wrap strings in `tr()` / `I18n.t()` with `%s` placeholders; bridge sentences are `Phrase` templates with `{name}` blanks (`crates/grus-godot/src/message.rs`), sent next to the English sentence. `cargo test -p grus-godot` (`i18n_coverage`) fails on a missing row or placeholder, and `i18n_smoke_test.tscn` on English left on screen, cut-off text or a button or picture without a hover name. That coverage test treats any multi-word string in a script as player text, except inside `assert`/`push_error`/`push_warning`, `res://` paths and `.name =` lines. Story captions and names are written in the Grus wiki on Notion, which is their source of truth. Japanese and Chinese glyphs come from the Noto fallbacks (`godot/assets/fonts/README.md`).

## Tests

Inline `#[cfg(test)] mod tests;` lives in sibling `src/<module>/tests.rs` files (excluded from the coverage gate); cross-module contracts live in `crates/grus-sim/tests/` (`system_order.rs`, `economy_flow.rs`, `occupancy_replan.rs`). Behavior that crosses the Godot boundary belongs in a GDScript smoke scene under `godot/scenes/` + `godot/scripts/`, driven through real UI/input paths rather than direct state pokes.

## Docs

Design specs and implementation plans live in `docs/superpowers/specs/` and `docs/superpowers/plans/`, named `YYYY-MM-DD-<ticket>-<slug>.md`. Read the relevant spec before changing an area it covers — they record locked contracts (command results, approach slots, reset/cutover ordering, tick order).
