# HPA-1108 — Playtest fixes design

[Linear issue and Boards A/B](https://linear.app/cwchanap/issue/HPA-1108/playtest-fixes-gate-repair-pacing-hud-clarity-fog-sound-mix-music-and) · [Implementation plan](../plans/2026-12-20-hpa-1108-playtest-fixes.md)

## Goal and scope

The third playtest (2026-12-19, main `eab2a8a`) found six problems:

- the match misses its 38–45 minute target;
- Gates fall early and cannot be repaired;
- the HUD makes players guess;
- the city starts in fog;
- the sound is thin;
- the wall looks unlike the painted art.

This PR fixes all six. The ticket asks for one PR.

Both blockers are merged. HPA-1106 added `godot/assets/audio/music/{prep,wave}_theme_loop.ogg`. HPA-1105 added the nine sprites under `godot/assets/structures/painted/` (`wall_*`, `gate_*`, `ruin_*`).

**In scope**

1. Workers repair damaged Walls and Gates for Scrap through the existing auto-builder. Pacing is retuned so a research-greedy player wins in 2,280–2,700 simulated seconds, and the Research Center (RC) lasts long enough for its alert to matter.
2. HUD clarity to Boards A and B: named build tiles, tooltips that fit, a sprite ghost with a range ring, a status line on a plate in plain words, and the research rate shown until the ETA drops under 90 minutes.
3. The walled city is explored at match start.
4. One-shots vary in pitch and volume, fights far from the camera play quieter, and `volume_db` is retuned by loudness tier.
5. The two HPA-1106 music loops play.
6. Walls, Gates, a lost Gate and the ruins render as the HPA-1105 painted sprites.

**Non-goals**

- No new player command, and no new `RejectReason`. Repair is automatic, so the numeric reject codes are unchanged. `ResumeConstruction` stays construction-only.
- No audio buses, no `AudioStreamPlayer3D`, no crossfade engine.
- No stretched wall quads. Units centred behind a wall stay visible above it (see part 6).
- No repair for buildings other than Walls and Gates, and no repair UI. Repair builders never leave the city interior, so Walls built outside the city are not repaired.
- No two-colour status text or bold tooltip titles. Both would need a `RichTextLabel`, and the smokes read `Label.text`.
- No hardening beyond what the tests below need. Old models and code paths are deleted outright, with no fallback.

## 1. Gate repair and pacing (`grus-sim`)

### Repair

A completed Team-1 Wall or Gate below full health is a **repair site**. Repair reuses the construction machinery in `buildings.rs`. Workers use the same `WorkerTask::ToConstruction` and `Constructing` tasks, the same `BuilderCensus`, the four-builder cap and `release_completed_sites`. Builders keep their remembered gathering source. When `destroy_building` runs, it already releases them. No new task variant is added.

The current code needs these changes:

- **Staffable site.**
  - Today `validated_site_from_entity` rejects every completed building with `Locked`. Split it into two validators:
    - a construction-only one, still used by `validate_resume_target` / `ResumeConstruction`;
    - a `staffable_site` one, used by `assign_builder` and `reassign_construction_legs`. It admits incomplete sites and also completed, repairable, damaged buildings.
- **Repair builders stay inside the city.**
  - Approach slots come in row-major order, the slot picker takes the first reachable one, and Team 1 may walk through Gates. A builder sent to the North or West Gate would walk out to the exterior row.
  - Closing Gates in the search is not enough. A destroyed Gate leaves open ground, so a worker can walk out through the gap to repair the Wall beside it. Movement replans also use normal team traversal again.
  - So every repair leg is **confined to the city interior**, the existing `fixture::starting_wall_interior()`. That rectangle stops one cell short of the ring, so it excludes the ring line, its Gates and any breach gap.
    - Only workers standing inside the interior are candidates.
    - Only perimeter slots inside the interior are offered.
    - The slot search, its reachability flood and the route expand only cells inside the interior. `GridMap` gains `find_path_within` and `reachable_until_within`, which take `area: Option<Footprint>`. `find_path` and `reachable_until` delegate with `None`, so their callers do not change.
    - `MoveOrder` gains `confine: Option<Footprint>`. Revision replans, the route step and the separation push all honour it, so a map change mid-walk cannot route a builder out. Every existing constructor passes `None`; the compiler lists them.
  - The repair search keeps its own `ReachabilityCache`, so its component memo never mixes with the unconfined one.
  - A Wall or Gate with no free interior slot that the worker can reach is skipped for that worker. Ordinary movement and construction do not change.
- **Staffing.**
  - The whole-second `sweep_idle_workers` visits repair sites after construction sites, in `BuildingId` order.
  - A repair site takes idle workers first, then the nearest gatherers (the `auto_staff_candidates(.., false)` order), up to `MAX_BUILDERS_PER_SITE`.
  - The repair pass does not re-check `is_idle_worker`. It skips only workers that already have `ToConstruction` or `Constructing`, and it passes `resume_source(world, entity)` so gatherers go back to their source.
  - Construction sites stay idle-only, exactly as today. Repair sites are skipped while the team has 0 Scrap.
- **Healing.**
  - `step_construction_tick` sorts its collected buildings by `BuildingId` before advancing them. The last Scrap therefore goes to a deterministic site.
  - Each repair site with working builders adds `REPAIR_HP_PER_BUILDER_SECOND × min(working, 4) × seconds` to a fractional `RepairProgress(f32)`.
  - For every whole `repair_hp_per_scrap(kind)` in progress, it pays 1 Scrap through `try_spend` and restores that HP, capped at max.
- **End.**
  - At full health, or when a payment fails, the site's builders are released through `release_completed_sites`, and `RepairProgress` is removed. No leftover progress can bank free HP.
  - The sweep restaffs a broke site once Scrap exists.
- **Order.** Repair runs inside `step_construction`, so the canonical tick order does not change.

**Price.** A full repair costs the kind's own Scrap build price, never more:

- `repair_hp_per_scrap(kind) = max_health / cost.scrap`. A Wall is 2,400 / 10 = 240 HP per Scrap, and a Gate is 600 / 30 = 20 HP per Scrap.
- The repair rate, not the price, limits how fast a breach is held. Repair is not a lever for draining the casual player's Scrap.

| Catalogue item | Start value | Meaning |
| --- | ---: | --- |
| `REPAIR_HP_PER_BUILDER_SECOND` | 25.0 | HP one arrived builder restores per second (4 builders restore a Gate in 6 s) |
| `fn repairable(kind)` | Wall, Gate | The only repairable kinds |
| `fn repair_hp_per_scrap(kind)` | `max_health / cost.scrap` | Full repair = build price |

### Lost Gates

A Gate at 0 HP is still despawned, and its cell opens as today. `destroy_building` pushes the cell into a new `LostGates(Vec<GridPos>)` resource, but only for a **completed** Gate. A destroyed Gate site leaves no broken gatehouse.

`claim_footprint_cells` is the single place every placement or seed blocks cells. It gains `&mut World` (both callers already have one) and removes any claimed cell from `LostGates`, so building on the cell clears the mark. `clear_match_world` removes the resource. The bridge exposes the list as `lost_gate_cells()`.

The game logic owns this state because the only Godot-side clue is a combat event whose `x`/`y` is the clamped closest point and can land on a neighbouring cell. Reset ordering also stays deterministic this way.

### Pacing

The levers are in `catalog.rs`, the only balance source. Try them in this order:

1. `RESEARCH_TARGET_POINTS`, starting at 24,000 → 32,000. Unlock and wave-boost thresholds are percentages, so they follow automatically.
2. Lab `research_per_second` (1.0).
3. Deeper digs only (L4+). L1–L3 prices and times stay as they are so the HPA-288 pre-wave gate (`underground_journey`) keeps its exact literals.

`BuildingKind::ResearchCenter.max_health` goes from 800 → 3,000 to start. The playtest RC lost 72% in 12 s, about 48 damage per second. At that rate 3,000 HP takes about 60 s to destroy, which gives the alert time to matter.

Two new release journeys in `crates/grus-sim/tests/match_pacing.rs` are the measuring tool. Both run through real `apply_player_command` calls on `seed_survival` with fog and the explored city. Both share a scripted player:

- It sends one worker to Food, one to Coal and two to Scrap.
- It trains Workers up to the starting population cap of 10. Each new worker goes to the safe source of the scarcest resource.
- It digs, then builds the L3 Tap followed by Labs.
- Once the first Lab is down, it places two Gun Turrets just inside each Gate.

The scripted policies are fixture code and may be adjusted to make a test meaningful. The outcome bounds may not change.

- **`research_greedy_wins_in_window`**: keeps digging and fills every completed slot with Labs. It must reach **Victory between 2,280 and 2,700 simulated seconds**.
- **`three_lab_casual_reaches_late_waves`**: stops at 3 Labs on L3, then keeps fortifying like a casual player.
  - It makes one defensive purchase per wave interval, cycling through the Gates. It buys a Crystal Lance if unlocked and affordable, else a Flame Tower if unlocked and affordable, else a Gun Turret.
  - It must still be **Playing when wave 16 launches**, so wave 15 is fully survived. `next_wave` passes 15 as wave 15 launches, so a loss during that wave would pass a "past wave 15" check.
  - It must have **exactly three completed Labs, all on L3**, read through `Underground::completed_rooms()`.
  - **Every scheduled purchase must return `Ok`.** A stalled economy also keeps Scrap low, so the Scrap bound alone cannot catch it.
  - Scrap must **never stay above 10,000 for 60 s**.
  - Repair must restore HP at least once, and no repair builder's cell may leave the city interior.
  - The run continues to Defeat or Victory, or to wave 25, for the timeline.

Both journeys log a timeline every 10 simulated seconds. Total Scrap mixes gathering, purchases and repair, so each is logged separately:

- Scrap gathered: the drop in deposits' `remaining`.
- Scrap spent on purchases: the costs of `Ok` commands.
- Scrap spent on repair: HP restored ÷ `repair_hp_per_scrap`. Only repair raises building HP.

The timeline also logs the wave, research %, each Gate's HP, lost Gates and repair builder cells.

`survival_balance.rs` keeps its role: a fixed defense that falls with no player input. Repair now runs automatically on its idle workers, so its bounds are re-measured and updated. It also gains an RC check: Defeat must come at least **45 s** after the RC's first damage.

## 2. HUD clarity

Gameplay data still flows from Bevy to Godot. Everything below is presentation, plus bridge text and data additions.

**Named tiles**

- `action_tile.tscn` gets a `Name` Label strip along the top edge (about 18 px, font 12, the dark price-band style, ellipsis on overrun).
- The icon is vertically **centred** in the ~30 px between the `Name` strip and the 24 px `Cost` band, with `icon_max_width` 28, so it overlaps neither.
- Tiles stay 86×72, and `BuildGrid` keeps exactly 9 Button children.
- `_build_common_tiles` fills `Name` from `HudHelpers.display_name(kind)` for the build tiles and the `TrainGrid` tiles (Worker, Guard, Rifleman), which share `action_tile.tscn`.

**Tooltip fits.** `frostline_theme.tres` `TooltipPanel/styles/panel` becomes its own `StyleBoxFlat`: dark fill, 1 px light border, 4 px radius, 12 px content margins. It no longer shares the 30 px 9-slice `plate.png` panel, whose border is deeper than its 12 px content margin. `tooltip_text` stays as it is.

**Ghost**

- `PlacementPreview` becomes a Node3D. Its `Footprint` child is a flat `MeshInstance3D` quad at y = 0.02 with the existing green or red `material_override`. The controller's `_preview_box` points at this child, so smokes that read `_preview_box.material_override` keep working.
- It also holds a `Sprite3D` with the kind's painted texture at 60% alpha. Walls and Gates use their horizontal sprite.
- For kinds whose catalogue entry has `range`, it adds a range ring: a ground quad with a small dashed rounded-rectangle shader, centred on the footprint centre, whose boundary is `range` cells from the nearest footprint edge or corner (the sim's combat range metric). A `Label3D` chip reads "Range N".
- The sprite layout comes from a new static `BuildingView.layout_painted_sprite(sprite, width, depth, pitch)`, extracted from `_apply_painted_sprite_layout`. The ghost, building views, lost-Gate marks and ruins all use it.
- The controller caches catalogue building range and footprint rows.

**Status plate**

- `HUD/CommandStatus` keeps its left and bottom anchoring, its 24 px height and its ≥3 px outline. It gains a dark `StyleBoxFlat` `normal` style, and its width follows the text, up to the current 504 px.
- Every status string that printed an enum name now prints plain words. A new bridge `fn reject_text(reason) -> &'static str` uses an exhaustive `match`, so the compiler rejects a missing variant.
  - Other rejects read "Can't do that: …".
  - Route failures read "Worker can't get there: …".
  - Batch summaries use the same words: `, {n} {reject_text}`.
- One `format_placement_reject(world, kind, anchor, reason)` helper builds the "Can't build there: …" text for both `placement_preview` (new `reject_text` field) and the placement command result.
  - When the reason is `Occupied`, it names the building in the way ("the Research Center is in the way").
  - It names a building only if `building_hidden_from_local_player` is false. A fog-hidden building is never named.
- The click path stops printing "Placement blocked (code N)". The controller strings that printed raw kind ids now use display names, and "Placing X — …" becomes "Placing X: left-click to place, right-click or Esc to cancel".

**Rate before ETA.** In `frostline_hud.gd`, while `eta_seconds >= 5400` the card's second line reads "N% · R.R points/s". Below that it shows "N% · ETA m:ss" as today.

Reject codes, `last_reject_code`, the snapshot fields and the enum order are unchanged.

## 3. Explored city at start

`visibility.rs` gains `pub fn explore_area(world, map: &GridMap, team, area: Footprint)`. It adds the area's in-bounds cells (`map.in_bounds`) to the team's explored set only, and is a no-op without a `VisibilityMap`. `packed_cell_states` indexes its cells without a bounds check, so an out-of-bounds cell must never enter the set.

`fixture.rs` exposes `starting_city_area()`, which is the interior plus the ring (x 78–177, y 46–145 on the current map). The bridge gets one helper, `seed_survival_world`, that runs `seed_match_world(seed_survival)` and then `explore_area(map, Team 1, starting_city_area())`. Boot and reset call it. The benchmark path is untouched.

Inside the ring, cells now start Explored, and the radius-10 bands stay Visible. Deposit 14 and the other inner deposits therefore start Explored. The fog smokes that used deposit 14 as an unexplored scout target change on purpose to exterior deposit 23 or 29. The "nearly all Unexplored" threshold drops from 4/5 to 2/3 of the map.

## 4. Sound variety, position and mix

All changes are in `combat_fx.gd`, which stays the single audio node.

- **Variety.** At `_ready`, `loop` is set on the inner `AudioStreamOggVorbis` first, which fixes the line-84 cast. Every one-shot combat cue's OGG is then wrapped in an `AudioStreamRandomizer` with `random_pitch = 1.06` (about ±1 semitone) and `random_volume_offset_db = 1.5`. Godot varies each playback this way. Alerts, stingers and loops are not wrapped.
- **Position.** `play_cue(cue_id, at := Vector2.INF)`. Combat cues pass the event's sim `x`/`y`.
  - Every frame the controller sets `_fx.listener_focus` to the camera's ground focus (the `_clamp_camera_to_map` formula, extracted into `_camera_focus()`), and `_fx.listener_radius` to half the visible ground width.
  - A pure `distance_db(at)` returns 0 dB within the radius and falls linearly to `FAR_DB = -12` dB at three radii, then holds there, so a far fight is never silent.
  - Godot applies a player's `volume_db` to every playback still sounding on it, so a far shot would turn down a near one already playing.
    - Each combat cue therefore gets `max_polyphony` (2) single-voice players, used in turn. Alerts, music and wind keep one voice.
    - `_players[cue_id]` holds the cue's voices, so `_players.size()` still counts logical cues. The 150 ms throttle stays per cue.
    - Each `play()` sets only the chosen voice's `volume_db = CUES[cue_id].volume_db + distance_db(at)`, from the table and never from the voice's current value.
    - `clear_all` restores every voice to its table value.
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

`set_music(phase, wave)` runs every frame next to `set_wind_phase`. It works from an explicit `_music_target`:

- In **Playing**, the target is `prep_theme` while `wave_snapshot().wave == 0`, and `wave_theme` after that.
- In **Start**, **Intro**, **Result** or before the first refresh, the target is none.
- In **Paused**, the target is unchanged.

A transition starts **only when the target changes**, never because of the players' current state, so per-frame calls cannot restart it. The old track fades out over 1.5 s and then stops, and the new track starts at its table volume.

Interruptions:

- **Pause** sets `stream_paused` on the tracks and pauses the fade tween. Resume plays both again. A pending fade end therefore cannot start the next track during Pause.
- **Target none** (Result, Start, Intro) kills both tweens and stops both tracks at once, with table volumes restored. No pending start survives.
- **Reset**: `clear_all` also clears `_music_target`. When a reset and START land in the same frame, the next call starts `prep_theme`. The per-frame wind reconcile already handles this case the same way.

The fade and the wave-horn duck (−10 dB for the horn's length, then 1 s back up) are separate tweens. Both use `set_ignore_time_scale(true)`, like the existing `combat_fx.gd` tweens, so smokes at 20× still see real-time fades. Starting a fade kills any duck. `clear_all` and `stop_and_drain` kill both tweens and restore table volumes.

The `.import` files already set `loop=true`, and HPA-1106 verified the loop seams.

## 6. Painted Walls, Gates, lost Gates and ruins

**Walls and Gates**

- `building_view.gd` drops the `MODELS` GLB branch.
- Wall and Gate become painted kinds with a `wall_shape` (`horizontal`, `vertical` or `corner`, default `horizontal`). A static `painted_texture_path(kind, shape)` returns `painted/wall_<shape>.png` / `painted/gate_<shape>.png` for them and `painted/<snake>.png` for every other kind.
- Both the finished sprite and an unfinished site's `RiseSprite` use that texture. `set_wall_shape()` swaps the texture on the existing sprites in place, then re-runs the rise clip and the health-bar seat. It never replaces `Model`.
- The HPA-1105 tiles are cut so the standard layout on a 1×1 cell reproduces the art's seams: a 512 px period across, and a 414 px pitch period down.

**Picking the shape**

- The controller's `_index_views` already maps all building views. It keeps a signature of the live Wall and Gate **view nodes**: their count plus the sum of their instance ids.
- A restart reseeds the same building ids, but new view nodes change the signature, so shapes are recomputed. `_clear_reset_state()` also clears the signature.
- When the signature changes, the controller builds a cell → kind map and calls `set_wall_shape()` on every view. Sites count as neighbours, so a run under construction keeps its look.
- The rules:
  - A Wall with only E/W neighbours is `horizontal`. With only N/S neighbours it is `vertical`. Anything else, including a corner, T-junction, cross or lone wall, is `corner`.
  - A Gate with only N/S neighbours is `vertical`. Otherwise it is `horizontal`.
  - This matches the HPA-1105 ring mock-up.

**Lost Gates.** A new `LostGates` node (`lost_gates.gd`) sits in `godot/scenes/battlefield.tscn` beside `Ruins` and `FogOfWar`. Each frame it polls `GrusBridge.lost_gate_cells()` and keeps exactly one `gate_destroyed.png` sprite per listed cell, so the reset path needs no cleanup.

**Ruins.** `ruins.gd` swaps its three GLBs for the three ruin PNGs, cycled the same way. Each sprite gets the standard layout at 4×4 size. The node's `scale = (cells.x, 1, cells.y)` line is removed, because with the sprite sized to 4×4 it would make a ruin 16×16. One child per rect keeps the fog mapping.

**Unit occlusion.** The 488 px wall art covers about 6 px of a unit standing on the north edge of the cell behind. A unit centred in that cell stands about 10 px above it. The quad stays at one cell, because stretching it would break the 414 px vertical seam. The wave smoke's occlusion probe is re-tuned to the art's real overlap and still asserts depth order.

**Cleanup.** `wall.glb`, `gate.glb`, `structure_albedo.png` and the three ruin GLBs, with their `.dvc` and `.import` files, are deleted once nothing references them.

## Contract changes at a glance

| Surface | Change |
| --- | --- |
| `catalog.rs` | `REPAIR_HP_PER_BUILDER_SECOND`, `repairable()`, `repair_hp_per_scrap()`, RC HP, research target (plus any measured pacing levers) |
| `buildings.rs` | `staffable_site` split; interior-confined repair search; repair pass in the sweep; id-sorted construction tick; `RepairProgress`; `claim_footprint_cells(&mut World, …)` clears `LostGates` |
| `map.rs` / `movement.rs` / `economy.rs` | `find_path_within` / `reachable_until_within`; `MoveOrder.confine`, honoured by replans, the route step and separation; the slot picker passes the area |
| `combat.rs` / `fixture.rs` | `LostGates` push on a completed Gate's death; removed in `clear_match_world`; `starting_city_area()` |
| `visibility.rs` | `explore_area(world, map, team, area)` with an in-bounds filter |
| Bridge | `reject_text`, `format_placement_reject` (fog-gated), `placement_preview.reject_text`, `lost_gate_cells()`, `seed_survival_world`, plain-word status text |
| GDScript | Tiles, tooltip theme, ghost and ring, status plate, research rate, audio randomizer, per-voice combat players, position and volume restore, music target state and interruptions, painted Wall/Gate/ruin/lost-Gate sprites |
| Tests and CI | `match_pacing.rs` added to the release balance job; `survival_balance` bounds; every smoke that asserted old status strings, ghost mesh, status size, GLBs, fog or 18 players |

## Risks

- **Repair can drain the workforce.** Taking gatherers for every damaged segment could stall the economy during waves. If the journeys show this, restrict repair staffing to idle workers. That is one flag, and the tuning step makes this call.
- **Pacing might not converge on the first lever.** The test bounds are fixed. The lever order above and the scripted policies are what may move. Each tuning run is recorded in the PR.
- **Large smoke churn.** Status strings, the ghost, fog and models are asserted in many places. The plan lists each file and line so none is missed.
