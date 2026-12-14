# HPA-1354 — Play the new sounds in game

**Status:** Implemented on this branch — post-review hardening verified locally (Godot smokes, macOS arm64) and hosted CI green on `255f639` (all 5 checks, run 49235303501).
**Linear:** [HPA-1354](https://linear.app/cwchanap/issue/HPA-1354/play-the-new-sounds-in-game)
**Dependency:** [HPA-1353 / PR #47](https://github.com/cwchanap/Grus/pull/47), merged; all 15 additional OGGs have DVC pointers and import sidecars on main.
**Prior contract:** [HPA-269 SFX design](2026-11-07-hpa-269-survival-sfx-design.md), Presentation integration. This follow-up implements the deferred routing. The decisions below supersede the earlier pilot-only/human-gate language and the older per-event missing-mapping and warning-latch implementation details.
**Implementation:** The draft containing this document and its [plan](../plans/2026-12-12-hpa-1354-play-new-sounds.md) is the single implementation PR for HPA-1354.

## Outcome and boundaries

The player hears the appropriate recorded attack, alien death, incoming-wave horn, cold alarm and victory/defeat cue during the existing survival game. Remove the synthesized attack blip entirely. Keep wind, Japanese intro voice/video, visual hit/tracer/corpse effects, minimap alerts, gameplay, camera and HUD unchanged. No new sounds, edits to binary assets/DVC pointers, new UI, Rust/bridge/simulation changes, music, audio middleware, custom player pool, new buses, runtime providers or additional smoke scenes. Use per-cue gain to mix the existing assets. A source-quality problem that gain cannot solve belongs in a separate sound task.

### Current baseline (main d4abf6ae)

- `godot/scripts/combat_fx.gd` has four entries (generic_blip, gun_turret_fire, swarmer_death, winter_wind), one native AudioStreamPlayer per cue, a global per-cue 150 ms throttle, and `_make_blip()` as a fallback; `clear_all()`, `stop_and_drain()` and `_exit_tree()` already handle the player registry.
- `battlefield_controller.gd::_process()` already runs `_index_views()` before `_refresh_session()` and assigns `_previous_unit_kinds = _unit_kinds` after it, even outside Playing. `_dispatch_combat_event()` already looks up the Swarmer death in current/previous maps and GunTurret in the current building map. Reuse this work, do not add another scan or event payload.
- `_refresh_session()` reads one session snapshot, drains combat only while Playing or on the first Result frame, and updates the existing overlay. `_refresh_hud()` reads economy and wave snapshots each frame. `_wind_phase()` additionally exposes Intro; the intro handoff calls `_refresh_session()` synchronously.
- `_clear_reset_state()` is used by the Restart handler and the bridge command-feedback Ready revision (including direct fixture reset/start). It already stops all cues and clears telemetry. The audio edge latches must recover independently of the CombatFx cleanup.
- HPA-1353 generated the remaining assets separately; the audio README records the measurements and warns that Behemoth attack/death are bass-heavy. The actual audio bytes are restored through DVC, not checked into Git.

## Cue inventory and routing

Exactly 18 unique preloaded OGG streams in one `const CUES` dictionary in CombatFx. Paths below are relative to `res://assets/audio/`. All have explicit initial `volume_db`, `max_polyphony` and loop flag (or a false default). In `_ready`, assign `(player.stream as AudioStreamOggVorbis).loop = bool(spec.get("loop", false))` for every stream, so the table overrides import-sidecar loop settings for one-shots as well as wind; combat entries alone use the existing 150 ms wall-clock per-cue throttle (the four alert rows opt out; wind is managed separately). Proposed starting gains retain the pilot values and use the same conservative range for the other attacks/deaths; these are tunable in the implementation, not a balance requirement.

| Route | Cue ID | OGG path | Initial dB | Voices |
| --- | --- | --- | ---: | ---: |
| GunTurret attack | gun_turret_fire | combat/gun_turret_fire.ogg | -12 | 2 |
| FlameTower attack | flame_tower_fire | combat/flame_tower_fire.ogg | -14 | 2 |
| CrystalLance attack | crystal_lance_fire | combat/crystal_lance_fire.ogg | -14 | 2 |
| Guard attack | guard_attack | combat/guard_attack.ogg | -14 | 2 |
| Rifleman attack | rifleman_shot | combat/rifleman_shot.ogg | -14 | 2 |
| Swarmer attack | swarmer_attack | combat/swarmer_attack.ogg | -14 | 2 |
| Spitter attack | spitter_attack | combat/spitter_attack.ogg | -14 | 2 |
| Brute attack | brute_attack | combat/brute_attack.ogg | -14 | 2 |
| Behemoth attack | behemoth_attack | combat/behemoth_attack.ogg | -12 | 2 |
| Swarmer killed | swarmer_death | combat/swarmer_death.ogg | -12 | 2 |
| Spitter killed | spitter_death | combat/spitter_death.ogg | -12 | 2 |
| Brute killed | brute_death | combat/brute_death.ogg | -14 | 2 |
| Behemoth killed | behemoth_death | combat/behemoth_death.ogg | -12 | 2 |
| Wave announced | wave_horn | alerts/wave_horn.ogg | -10 | 1 |
| Warm to cold | freeze_warning | alerts/freeze_warning.ogg | -10 | 1 |
| Team 1 wins | victory | alerts/victory.ogg | -10 | 1 |
| Team 2 wins | defeat | alerts/defeat.ogg | -10 | 1 |
| Intro/Playing wind | winter_wind | ambience/winter_wind_loop.ogg | -25 | 1 |

Use two small constants, `ATTACK_CUES` and `DEATH_CUES`, keyed by the exact kind strings in the table; values are cue IDs. No duplicate asset/gain definitions and no separate runtime supported-kind registry. In _ready, assert that every route value names an existing CUES entry. The existing combat lifecycle smoke derives the expected attack-kind set from units and buildings with a `damage` field in GrusBridge.catalogue_snapshot() (the bridge only serializes that field for combatants; see lib.rs set_combat_fields), plus the four alien kinds omitted by the human-only unit catalogue. Assert exact key sets, distinct mapped cues and the expected route IDs/resources in the table (a swapped route is not correct just because both IDs exist). Only the alien set needs to be enumerated separately from the catalogue. A missing known route is a failing smoke, not a separate per-event push_error registry; missing preloads fail at script load. Unknown/empty lookup is silent, including Worker, other noncombatants, and friendly or building deaths. Remove play_hit_cue, generic_blip, _make_blip and fallback stream creation.

## Event and phase behavior

### Combat

Reuse current unit/building kind maps and the existing event dispatch. Only a positive attacker ID with the explicit payload attacker_kind of unit or building can resolve an attack cue; do not fall through from an unrecognized type to unit. Use the corresponding current map and ATTACK_CUES; never recover attacker=0 or missing identity from previous maps, sim data or positions. The bridge already scrubs hidden or dead attackers; preserve the existing Rust fog regression. For killed=true and target_kind=unit, resolve target kind using current then previous unit kind map and DEATH_CUES; friendly units and building deaths are silent. Attack and death may both play for a kill. Keep all tracer, hit, corpse, action pose and minimap behavior unchanged. No new bridge payload or scan; clear `_unit_kinds`, `_building_kinds` and `_previous_unit_kinds` in the existing `_clear_reset_state()` before reindexing, not via a new reset mechanism.

### Snapshot edges

Fetch economy and wave once in _refresh_hud and use the same dicts for the HUD and the audio edge checks, after _refresh_session has set the phase. No additional polling or sim state; the only timing state is the controller-local freeze dwell below.

- Wave: `warning = not incoming_zones.is_empty()`; start `_was_warning = false`. Play wave_horn only when Playing and warning and not _was_warning; assign _was_warning = warning in all phases. This is one cue per observed continuous warning window, not per entry zone. The current catalogue has a 30 s warning in a 100 s wave interval (70 s quiet gap); a new match has 300 s prep. These are the current supported timing assumptions, including the 20x smoke. No wave ID latch or custom reset epoch.
- Freeze: derive cold from `float(economy.get("surface_efficiency", 1.0)) < 1.0` (same HUD predicate). Play freeze_warning only while Playing on the cold rising edge reported by `_update_freeze_cold`. The latch still observes cold in every phase, so a condition already observed in Paused/Start/Result does not replay on Resume. Warm re-arms the latch only after the surface stays warm for `FREEZE_REARM_SECONDS` (5 s of scaled Playing time): one Coal fuels a furnace for only 2 s, so coal-starved warm flicker never re-arms while a sustained recovery does.
- Fresh fixture snapshots are no-warning and warm (WaveState/HeatState default). The wave latch re-arms naturally; the existing controller reset cleanup starts the freeze latch re-armed and zeroes its dwell so no cross-match state survives a direct reset+start. Do not reset the latches inside CombatFx. The existing Ready cleanup still stops playback and clears counts.
- Result: reuse result_frame in _refresh_session; after the settle-tick combat drain, call a tiny CombatFx.play_result_cue(winner_team) (Team 1 -> victory; Team 2 -> defeat; otherwise silent). The helper owns only the winner-to-cue mapping, not the Result edge. No replays or stop of the killing-blow cue. Existing HUD refresh and session lock timing stay unchanged.
- Wind: explicit OGG loop=true; start if stopped in Intro/Playing, unpause without a new start count, pause in Paused, stop in Start unless Intro and in Result. Reconcile _wind_phase() each frame while not _shutting_down so a direct reset+start without a visible phase edge restarts wind. Preserve immediate intro open/close calls and seamless handoff; guard the intro-close shutdown path too. Never emulate looping by restarting after natural playback ends.

### Cleanup and mixing

Keep the existing per-cue 150 ms wall-clock throttle for combat one-shots; the four alert/stinger rows set throttle=false (default true, wind has its existing separate path). No additional player pool. Warnings/stingers are edge-deduplicated by the controller. The freeze edge uses scaled Playing-time warm dwell rather than a wall-clock cooldown, so a legitimate rapid cold transition after a sustained recovery is not swallowed, especially at 20x. Independent timestamps allow different combat cues together. Increment cue_counts after an accepted player.play request, wind only on start. Counts measure requests, not audibility. Preserve clear_all, _has_played_audio, stop_and_drain and _exit_tree across the expanded registry; stop all cues and clear timestamps/counts on reset, normalize stream_paused before the next session, and do not start audio during shutdown.

## Acceptance (implementation PR; unchecked today)

- Combat lifecycle smoke: exact 18 unique non-null OGG players and paths, intended polyphony and only wind looping; attack/death route coverage derived from catalogue plus aliens, exact expected cue IDs, valid route targets and silent unmapped kinds. Retarget its existing throttle/clear_all assertions to a combat cue; one short alert opt-out assertion. No private kind-map mutation or exhaustive synthetic event matrix.
- Existing real combat lifecycle journey: positive Guard/visible attack delta after the manual drain observer stops, actual defeat stinger +1 and other stinger unchanged, no replay across subsequent real frames before the existing synthetic HPA-1349 phase rewind (see plan), restart clears telemetry. Test Team 1/2/unknown winner mapping by calling the same small production result-cue helper in the existing cue telemetry leg, then clear counts before the real journey. The current Victory HUD probe is presentation-only, NOT a live victory journey; do not add a full survival win or test-only sim hook for this audio task. Existing Rust survival/research tests remain responsible for sim victory. Keep real GunTurret/Swarmer death deltas in defenses smoke, existing fog checks and all visual assertions.
- Parent combat lifecycle smoke (also inherited by wave smoke): +1 horn on first live warning, no repeated frame or pause/resume replay while the same warning remains active; `_was_warning` false after launch/quiet and restart. Keep the wave subclass's concurrent presentation checks read-only until its existing probe gate; do not wait for a second wave in the defeat journey. Economy smoke: use its real 100% -> 94% -> 88% -> 100% heat leg for +1 first cold cue, no repeat while cold, and re-arm after sustained warm recovery; its synchronous controller probe pins that a two-second single-Coal warm pulse does not re-arm. Baseline counts after frame/Ready cleanup; do not use absolute lifetime counts across fixture resets. Keep existing restart, intro/wind and shutdown regressions; use at most a short reset+start wind assertion in an existing smoke if not already covered. No extra smoke scene or artificial multi-zone/rapid-announcement journeys.
- Hosted CI is the authoritative gate for all seven existing Godot smokes (success markers AND exit zero), exported bridge smoke, actual exported bevy-e2e (not skipped), Rust/coverage/lint and benchmark. Run touched smokes and existing shutdown checks locally where supported; do not duplicate Linux exports/benchmark on another host.
- One brief rendered desktop MCP check outside CI: start/skip intro, select/control units and observe a live wave/combat (accelerate the approach only if existing tooling supports it, then use normal speed for the sampled gameplay), pause/resume/restart where practical. Take one representative gameplay screenshot and check HUD/FX remain readable and unchanged (no Linear mockup). Use smoke telemetry for exact routing/edge counts; do not replay every smoke journey or require a second platform. Record MCP evidence or an explicit blocker. Real audio/peak capture is optional only if already available; no new loopback rig, bus, limiter or capture instrumentation. Document any audibility limits; no owner sign-off or assertion that counts prove sound quality.

## Risks and decisions

One PR, no new asset generation. Nine attacks + four alien deaths + four alerts + wind = 18. Data-driven route validation and simple observed edge booleans are sufficient for the current timing; no future-proof audio framework. The asset README warns that Behemoth recordings are sub-bass-heavy; tune CUES gain only and document limitations. A recording that cannot be improved with gain belongs in a separate sound task. Automated tests verify wiring, not subjective mix quality. Keep the short MCP visual check because it is a project acceptance requirement, not a new CI stage.
