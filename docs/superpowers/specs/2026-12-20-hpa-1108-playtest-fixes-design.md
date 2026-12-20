# HPA-1108 — Playtest fixes design

[Linear issue and Boards A/B](https://linear.app/cwchanap/issue/HPA-1108/playtest-fixes-gate-repair-pacing-hud-clarity-fog-sound-mix-music-and) · [Implementation plan](../plans/2026-12-20-hpa-1108-playtest-fixes.md)

## Goal and scope

The third playtest (2026-12-19, main `eab2a8a`) found six problems: the match misses its 38–45 minute target, Gates fall early and cannot be repaired, the HUD makes players guess, the city starts in fog, the sound is thin, and the wall looks unlike the painted art. This PR fixes all six. The ticket asks for one PR.

Both blockers are merged. HPA-1106 added `godot/assets/audio/music/{prep,wave}_theme_loop.ogg`. HPA-1105 added the nine sprites under `godot/assets/structures/painted/` (`wall_*`, `gate_*`, `ruin_*`).

**In scope**

1. Workers repair damaged Walls and Gates for Scrap through the existing auto-builder. Pacing is retuned so a research-greedy player wins in 2,280–2,700 simulated seconds, and the Research Center (RC) lasts long enough for its alert to matter.
2. HUD clarity to Boards A and B: named build tiles, tooltips that fit, a sprite ghost with a range ring, a status line on a plate in plain words, and the research rate shown until the ETA drops under 90 minutes.
3. The walled city is explored at match start.
4. One-shots vary in pitch and volume, fights far from the camera play quieter, and `volume_db` is retuned by loudness tier.
5. The two HPA-1106 music loops play.
6. Walls, Gates, a lost Gate and the ruins render as the HPA-1105 painted sprites.

**Non-goals**

- No new player command, and no new `RejectReason`. Repair is automatic, so the numeric reject codes are unchanged.
- No audio buses, no `AudioStreamPlayer3D`, no crossfade engine. Earlier sound specs ruled buses out, and this PR still has no need for them.
- No stretched wall quads. Units centred behind a wall stay visible above it (see part 6).
- No repair for buildings other than Walls and Gates, and no repair UI.
- No two-colour status text or bold tooltip titles. Both would need a `RichTextLabel`, and the smokes read `Label.text`.
- No hardening beyond what the tests below need. Old models and code paths are deleted outright, with no fallback.

## 1. Gate repair and pacing (`grus-sim`)

### Repair

A completed Team-1 Wall or Gate below full health is a **repair site**. Repair reuses the construction machinery in `buildings.rs`. Workers use the same `WorkerTask::ToConstruction` and `Constructing` tasks, the same `BuilderCensus`, the four-builder cap and the approach slots. Workers keep their remembered gathering source and go back to it when the job ends. No new task variant is added.

- **Staffing.** The whole-second `sweep_idle_workers` pass already visits incomplete sites in `BuildingId` order. It now also visits repair sites, after the construction sites. A repair site takes candidates in the new-site order (idle workers first, then the nearest gatherers), up to `MAX_BUILDERS_PER_SITE`. Construction sites stay idle-only. Repair sites are skipped while the team has 0 Scrap.
- **Healing.** In `step_construction_tick`, each repair site with working builders adds `REPAIR_HP_PER_BUILDER_SECOND × min(working, 4) × seconds` to a fractional `RepairProgress(f32)` component. For every whole `REPAIR_HP_PER_SCRAP` in progress, the site pays 1 Scrap through `try_spend` and restores that much HP, capped at max.
- **End.** A site at full health is released exactly like a completed site: its builders go through `release_completed_sites` and return to their source. If a Scrap payment fails, the site's builders are released the same way and healing stops. The sweep restaffs it once Scrap exists.
- **Destroyed mid-repair.** No change is needed: `destroy_building` already releases every worker whose task names the building.
- **Order.** Repair runs inside `step_construction`, so the canonical tick order does not change. Damage taken in combat earlier in a tick can be repaired by construction later in the same tick.

New catalogue entries, all starting points for tuning:

| Constant | Start value | Meaning |
| --- | ---: | --- |
| `REPAIR_HP_PER_BUILDER_SECOND` | 25.0 | HP one arrived builder restores per second |
| `REPAIR_HP_PER_SCRAP` | 5 | HP bought by 1 Scrap (a full Gate costs 120 Scrap, a full Wall 480) |
| `fn repairable(kind)` | Wall, Gate | The only repairable kinds |

### Lost Gates

A Gate at 0 HP is still despawned, and its cell opens as today. `destroy_building` also pushes the cell into a new `LostGates(Vec<GridPos>)` resource. `claim_footprint_cells` is the single place every placement or seed blocks cells. It removes any claimed cell from `LostGates`, so building on the cell clears the mark. `clear_match_world` removes the resource. The bridge exposes the list as `lost_gate_cells()`. The game logic owns this state because the only Godot-side clue is a combat event whose `x`/`y` is the clamped closest point and can land on a neighbouring cell. Reset ordering also stays deterministic this way.

### Pacing

The levers are in `catalog.rs`, the only balance source. Try them in this order:

1. `RESEARCH_TARGET_POINTS`, starting at 24,000 → 32,000. Unlock and wave-boost thresholds are percentages, so they follow automatically.
2. Lab `research_per_second` (1.0).
3. Deeper digs only (L4+). L1–L3 prices and times stay as they are so the HPA-288 pre-wave gate (`underground_journey`: L3 Tap+Lab before 300 s) keeps its exact literals.
4. Repair constants, used to control how much Scrap the casual player has left over.

`BuildingKind::ResearchCenter.max_health` goes from 800 → 3,000 to start. The playtest RC lost 72% in 12 s, about 48 damage per second. At that rate 3,000 HP takes about 60 s to destroy, which gives the alert time to matter.

Two new release journeys in `crates/grus-sim/tests/match_pacing.rs` are the measuring tool. Both run through real `apply_player_command` calls on `seed_survival` with fog and the explored city. Each test has a defense: two Gun Turrets placed just inside each Gate as soon as the L3 Lab is down. The scripted defense is fixture code and may be adjusted to make a test meaningful. The outcome bounds may not change.

- `research_greedy_wins_in_window`: keeps digging and fills every completed slot with Labs (one L3 Tap first for heat). It must reach **Victory between 2,280 and 2,700 simulated seconds**.
- `three_lab_casual_reaches_late_waves`: stops at 3 Labs on L3. It must survive past **wave 15**, and Scrap must **never stay above 10,000 for 60 s**. The run continues to Defeat or Victory, whichever comes first, or to wave 25.

`survival_balance.rs` keeps its role: a fixed defense that falls with no player input. Repair now runs automatically on its idle workers, so its bounds are re-measured and updated. It also gains an RC check: Defeat must come at least **45 s** after the RC's first damage.

## 2. HUD clarity

Gameplay data still flows from Bevy to Godot. Everything below is presentation, plus three bridge text and data additions.

- **Named tiles.** `action_tile.tscn` gets a `Name` Label strip along the top edge (font 12, the dark price-band style, ellipsis on overrun). It is filled from `HudHelpers.display_name(kind)` in `_build_common_tiles`. The icon shrinks to `icon_max_width` 36, the cost band stays at the bottom, and the tiles stay 86×72. `BuildGrid` keeps exactly 9 Button children.
- **Tooltip fits.** `frostline_theme.tres` `TooltipPanel/styles/panel` becomes its own `StyleBoxFlat`: dark fill, 1 px light border, 4 px radius, 12 px content margins. It no longer shares the 30 px 9-slice `plate.png` panel, whose border is deeper than its 12 px content margin. `tooltip_text` stays as it is, because smokes check its lines.
- **Ghost.** `PlacementPreview` becomes a Node3D that holds three things:
  - a flat footprint quad, tinted green when valid and red when blocked;
  - a `Sprite3D` with the kind's painted texture at 60% alpha. Walls and Gates use their horizontal sprite.
  - a range ring, for kinds whose catalogue entry has `range`: a ground quad with a small dashed-circle shader, centred on the footprint centre (where the sim measures range), with radius = `range` cells. A `Label3D` chip reads "Range N".

  The sprite layout comes from a new static `BuildingView.layout_painted_sprite(sprite, width, depth, pitch)`, extracted from `_apply_painted_sprite_layout`. The ghost, the building views, the lost-Gate marks and the ruins all use it. The controller caches catalogue building ranges beside the unit cache it already keeps.
- **Status plate.** `HUD/CommandStatus` gets a dark `StyleBoxFlat` `normal` style, and its width follows the text. Every status string that printed an enum name now prints plain words. A new bridge `fn reject_text(reason) -> &'static str` uses an exhaustive `match`, so the compiler rejects a missing variant.
  - Placement results read "Can't build there: …".
  - Other rejects read "Can't do that: …".
  - Route failures read "Worker can't get there: …".
  - Batch summaries use the same words: `, {n} {reject_text}`.
  - When the placement reject is `Occupied` and a building is in the way, the text names it, as in "the Research Center is in the way". This needs a small camel-case display-name helper in Rust.
  - `placement_preview` gains a `reject_text` field, so the click path stops printing "Placement blocked (code N)".
  - The controller strings that printed raw kind ids now use display names, and "Placing X — …" becomes "Placing X: left-click to place, right-click or Esc to cancel".
- **Rate before ETA.** In `frostline_hud.gd`, while `eta_seconds >= 5400` the card's second line reads "N% · R.R points/s". Below that it shows "N% · ETA m:ss" as today.

Reject codes, `last_reject_code`, the snapshot fields and the enum order are unchanged.

## 3. Explored city at start

`visibility.rs` gains `pub fn explore_area(world, team, area: Footprint)`. It adds cells to the team's explored set only, and is a no-op without a `VisibilityMap`. `fixture.rs` exposes `starting_city_area()`, which is the interior plus the ring (x 78–177, y 46–145 on the current map). The bridge gets one helper, `seed_survival_world`, that runs `seed_match_world(seed_survival)` and then `explore_area(Team 1, starting_city_area())`. Boot and reset call it. The benchmark path is untouched.

Inside the ring, cells now start Explored, and the radius-10 bands stay Visible. Deposit 14 and the other inner deposits therefore start Explored. The fog smokes that used deposit 14 as an unexplored scout target change on purpose to exterior deposit 23 or 29. The "nearly all Unexplored" threshold drops from 4/5 to 2/3 of the map.

## 4. Sound variety, position and mix

All changes are in `combat_fx.gd`, which stays the single audio node.

- **Variety.** At `_ready`, every one-shot combat cue's stream is wrapped in an `AudioStreamRandomizer` with `random_pitch = 1.06` (about ±1 semitone) and `random_volume_offset_db = 1.5`. Godot varies each playback this way with no custom code. Alerts, stingers and loops are not wrapped.
- **Position.** `play_cue(cue_id, at := Vector2.INF)`. Combat cues pass the event's sim `x`/`y`. Every frame the controller sets `_fx.listener_focus`, the camera's ground focus (the `_clamp_camera_to_map` formula, extracted into `_camera_focus()`), and `_fx.listener_radius`, half the visible ground width. A pure `distance_db(at)` returns 0 dB within the radius and falls linearly to `FAR_DB = -12` dB at three radii, then holds there, so a far fight is never silent. The offset is applied to the player's `volume_db` at play time, on top of the table value.
- **Mix.** Each `volume_db` is set so the cue's effective loudness (file LUFS + `volume_db`) lands on its tier:

| Tier | Cues | Target LUFS |
| --- | --- | ---: |
| Alert | wave_horn, freeze_warning, victory, defeat | −20 |
| Heavy combat | brute and behemoth attack and death | −25 |
| Combat | every other attack and death cue | −27 |
| Music bed | prep_theme, wave_theme | −32 |
| Ambience | winter_wind (unchanged) | −45.5 |

The ticket's measurements give a starting point, for example freeze_warning −10 → −1 and spitter_death −12 → −2. The implementer measures every file with `ffmpeg … ebur128` after `dvc pull`, sets the final values, and records them in `godot/assets/audio/README.md`. The overall span from the loudest cue to the quietest one-shot goes from 15 LU to 7 LU.

## 5. Music

The two loops become two more rows in `CUES`: `prep_theme` and `wave_theme`, with `loop: true`, `throttle: false` and polyphony 1. Their players therefore inherit `clear_all`, `_exit_tree` and the shutdown `stop_and_drain` with no new lifecycle code. `_players` grows from 18 to 20.

`set_music(phase, wave)` runs every frame next to `set_wind_phase`. Its rules:

- In **Playing**, the prep theme plays while `wave_snapshot().wave == 0`, and the wave theme plays afterwards. The switch fades the old track out over 1.5 s with a tween, then starts the new one.
- In **Paused**, the playing track is paused (`stream_paused`).
- In **Start**, **Intro**, **Result** or before the first refresh, both tracks stop.
- When `play_cue("wave_horn")` fires, the playing track ducks 10 dB for the horn's length and recovers over 1 s.
- Restart stops both through `clear_all`.

The `.import` files already set `loop=true`, and HPA-1106 verified the loop seams.

## 6. Painted Walls, Gates, lost Gates and ruins

- **Walls and Gates.** `building_view.gd` drops the `MODELS` GLB branch. Wall and Gate become painted kinds with a `wall_shape` (`horizontal`, `vertical` or `corner`) and use the standard sprite layout on their 1×1 cell. The HPA-1105 tiles are cut so that this layout reproduces the art's seams: a 512 px period across, and a 414 px pitch period down.
- **Picking the shape.** The controller's `_index_views` already maps all building views. When the set of Wall and Gate view ids changes, it builds a cell → kind map and calls `view.set_wall_shape()` on each one. Sites count as neighbours, so a run under construction keeps its look.
  - A Wall with only E/W neighbours is `horizontal`. With only N/S neighbours it is `vertical`. Anything else, including a corner, T-junction, cross or lone wall, is `corner`.
  - A Gate with only N/S neighbours is `vertical`. Otherwise it is `horizontal`.
  - This matches the HPA-1105 ring mock-up.
- **Lost Gates.** A new `lost_gates.gd` node polls `GrusBridge.lost_gate_cells()` each frame. It keeps exactly one `gate_destroyed.png` sprite per listed cell, so the reset path needs no cleanup.
- **Ruins.** `ruins.gd` swaps its three GLBs for the three ruin PNGs, cycled the same way. Each sprite gets the standard layout at 4×4 size. One child per rect keeps the fog mapping.
- **Unit occlusion.** The 488 px wall art covers about 6 px of a unit standing on the north edge of the cell behind. A unit centred in that cell stands about 10 px above it. The quad stays at one cell, because stretching it would break the 414 px vertical seam. The wave smoke's occlusion probe is re-tuned to the art's real overlap and still asserts depth order.
- **Cleanup.** `wall.glb`, `gate.glb` and the three ruin GLBs, with their `.dvc` and `.import` files, are deleted once nothing references them.

## Contract changes at a glance

| Surface | Change |
| --- | --- |
| `catalog.rs` | Repair constants, `repairable()`, RC HP, research target (plus any measured pacing levers) |
| `buildings.rs` | Repair sites in the sweep and construction tick; `RepairProgress`; `LostGates` cleared on claim |
| `combat.rs` / `fixture.rs` | `LostGates` push on Gate death; removed in `clear_match_world`; `starting_city_area()` |
| `visibility.rs` | `explore_area` |
| Bridge | `reject_text`, `placement_preview.reject_text`, `lost_gate_cells()`, `seed_survival_world`, plain-word status text |
| GDScript | Tiles, tooltip theme, ghost and ring, status plate, research rate, audio randomizer and position, music rows, painted Wall/Gate/ruin/lost-Gate sprites |
| Tests and CI | `match_pacing.rs` added to the release balance job; `survival_balance` bounds; every smoke that asserted old status strings, GLBs, fog or 18 players |

## Risks

- **Repair can drain the workforce.** Taking gatherers for every damaged segment could stall the economy during waves. If the journeys show this, restrict repair staffing to idle workers. That is one flag, and the tuning step makes this call.
- **Pacing might not converge on the first lever.** The test bounds are fixed. The lever order above and the scripted defense are what may move. Each tuning run is recorded in the PR.
- **Large smoke churn.** Status strings, fog and models are asserted in many places. The plan lists each file so none is missed.
