# HPA-1354 — Play the new sounds in game

**Status:** Proposed design; no implementation or verification claimed.
**Linear:** [HPA-1354](https://linear.app/cwchanap/issue/HPA-1354/play-the-new-sounds-in-game)
**Dependency:** [HPA-1353 / PR #47](https://github.com/cwchanap/Grus/pull/47), merged; all 15 additional OGGs have DVC pointers and import sidecars on main.
**Prior contract:** [HPA-269 SFX design](2026-11-07-hpa-269-survival-sfx-design.md), Presentation integration. This follow-up implements the deferred routing; the older pilot-only/human-gate language is not a new asset-generation requirement.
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

Exactly 18 unique preloaded OGG streams in one `const CUES` dictionary in CombatFx. Paths below are relative to `res://assets/audio/`. All have explicit initial `volume_db`, `max_polyphony` and loop flag (or an unambiguous false default); combat entries alone use the existing 150 ms wall-clock per-cue throttle. Proposed starting gains retain the pilot values and use the same conservative range for the other attacks/deaths; these are tunable in the implementation, not a balance requirement.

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

Confirm exact view metadata spelling against catalogue/bridge (GunTurret, FlameTower, CrystalLance, Guard, Rifleman, Swarmer, Spitter, Brute, Behemoth). A small attack route map and alien-death route map in CombatFx may point to cue IDs; they contain no gain, asset or playback duplication. Provide narrow helpers such as play_attack_cue(kind) and play_alien_death_cue(kind). Known supported attacker/death kinds missing their mapping/player are programmer errors (push_error), not silent fallbacks. Test the expected nine/four sets independently of the implementation maps. Unknown/empty kinds, Worker, non-attacking structures, and friendly units/buildings dying do not produce an error or a sound. Remove play_hit_cue, generic_blip, _make_blip and fallback stream creation; preload failures must fail loudly, no synthetic substitute.

## Event and phase behavior

### Combat

Continue using existing bridge events and visual dispatch order. Resolve attacker kind from current unit/building kind dictionaries by the payload's attacker_kind and attacker ID; only positive IDs can have an attack cue. Never recover a scrubbed attacker=0 through previous maps, other sim data, nearest node or target coordinates. This preserves fog secrecy; visual hit/death/minimap feedback remains unchanged. Unknown/noncombat attackers are silent. For killed=true and target_kind=unit, use target_id and current then previous unit kind (because the view may already be freed); only four aliens have death cues. Friendly and building kills still produce existing visuals, no death audio. Attack/death can both play for one kill. No event read outside the existing drain, no per-hit node allocations for audio, no new bridge data. Retain corpse capture and action poses. Keep current then previous snapshot order, clear stale view-kind caches on the existing reset epoch before reindexing if necessary; never use a previous-match identity.

### Snapshot edges

In the normal frame pass fetch economy and wave once each (today read by _refresh_hud); pass those same dictionaries to HUD and a small controller cue-edge helper. Do not add a second poll, sim state, new timer or public API. Keep _refresh_session callable by the intro close path without making it depend on a second HUD refresh; let the regular process pass update warning/cold edges after the session phase is current.

- Wave: _horn_wave starts at 0. On empty incoming_zones, reset it to 0 regardless of phase. Otherwise only while Playing and next_wave differs, play wave_horn and store next_wave. One horn per announced wave, including a multi-zone wave; no replay while the window is held or on pause/resume of that already-announced wave. The quiet interval/new fixture re-arms it.
- Freeze: _was_cold starts false. On every frame, even Start, Paused and Result, derive cold from float(economy.get("surface_efficiency", 1.0)) < 1.0 (same HUD predicate). Only Playing && cold && !_was_cold plays freeze_warning. Store cold in every phase, so warm recovery re-arms and a deficit observed while paused does not replay on Resume.
- Result: in _refresh_session, keep result_frame = first entry into Result. Drain and dispatch all settle-tick events first; then play victory for winner_team==1 or defeat for winner_team==2. No cue for an invalid/absent winner (report unexpected result if appropriate; do not guess). No stinger on subsequent frames, a pause or resume. Do not stop combat players before the stinger. Preserve existing HUD refresh timing.
- Wind: keep explicit loop=true on the OGG stream at initialization. Start in Intro or Playing if stopped; resume a paused stream without a new start count; pause in Paused; stop in Start (unless Intro) and Result. Reconcile from _wind_phase() on normal frames (even if a reset+start hides the phase edge), preserve existing immediate intro open/close calls and seamless handoff. Never restart on a frame during _shutting_down, including intro-close callbacks invoked by request_quit. No restart-on-loop-expiry workaround.

### Cleanup and mixing

Only combat cues share the 150 ms throttle rule; each has independent timestamps, so different cues coexist. Warnings/stingers have their own native one-voice player and are already edge-deduplicated; they must not be dropped due to a wall-clock throttle, even at 20x or immediately following reset/recovery. Increment cue_counts only after an accepted player.play request (wind count only on start, not unpause). This is telemetry of playback requests, not proof of audibility. Keep clear_all stopping every registered player, clearing counts and timestamps, visuals/corpses, and normalizing stream_paused before the next session. Preserve _has_played_audio / stop_and_drain / _exit_tree behavior and the shutdown guard; no new drain/pool. Warning/cold latches belong to controller snapshots, not clear_all. On reset use the observed fresh warm/no-warning snapshot to re-arm; for reset+start within one frame the existing Ready revision is an explicit epoch and can reset controller-only latches if needed, never rely on calling CombatFx.clear_all to reset edge identity. Tests must exercise direct bridge reset too (baseline after reset settles, since the current controller may clear counts on Ready). Preserve real-time playback and native max_polyphony. No audio resources regenerated.

## Acceptance (implementation PR, all unchecked today)

- All 18 exact OGG paths restore/import and are non-null preloaded streams with expected polyphony and only wind looping. Existing combat lifecycle smoke independently checks expected cue IDs, route sets, valid mapping targets, no generic/synthetic path; route tests cover all nine attackers, four alien deaths, unknown/Worker, friendly/building kills, scrubbed attacker 0, current vs previous target and the unchanged visual feedback. No extra smoke scene.
- Existing combat/defenses smokes exercise real controller event drain and real turret/Guard/alien kill cues; use positive count deltas, not exact per-hit counts at 20x. Demonstrate controller-produced playback after the combat smoke's manual observer stops draining events. Keep tracer/action/corpse tests.
- Existing wave/economy/combat lifecycle smokes exercise exact +1 warning/cold/outcome deltas using live snapshots and phase transitions; no replay on repeated frames, paused/resumed warning, cold recovery, Start/reset, multi-zone warning and Result. Cover direct bridge reset and reset+start without an intervening rendered Start; compare counts relative to settled baselines. Test distinct close-together valid transitions (not combat-throttled). Preserve all existing wind intro/pause/resume/restart/quit regressions.
- On one supported desktop platform, use Godot MCP (or available desktop/game MCP automation for the rendered Godot build) to drive Start/skip intro, a normal-speed wave with combat, pause/resume, cold and recovery, defeat and restart; use an existing reachable victory journey/checkpoint for victory. Use real inputs and authoritative snapshot/telemetry, record screenshots at warning/combat/cold/Result; visually check unchanged HUD/FX against main or baseline captures (no UI mockup on this ticket). Keep the fast CI smoke journeys in addition, not as a replacement for MCP acceptance. Verify restart stops old playback and re-arms warnings; quit exits cleanly. Record a normal-speed capture with audio (or test-only mixer/OS loopback capture) and inspect expected non-silent event windows, wind continuity, peaks/clipping and cue balance, especially Behemoth low-frequency content. If real audio capture is unavailable, report that check blocked rather than treating Dummy-driver counts as audible output. No human approval gate; subjective sound taste is not established by automated measurements.
- All seven existing Godot smoke scenes pass their CI markers, timeout and clean exit; exported bridge smoke and actual Linux bevy-e2e boot pass with GRUS_E2E_BINARY set; hosted CI green, including Rust/coverage gates and benchmark. Existing shutdown audio runner/test remain green. No platform-specific changes, so one desktop MCP run is sufficient. No additional PR for this ticket.

## Risks and decisions

The existing spec is explicit about routing and phase edges; use it rather than a general audio framework. Nine combat routes + four death routes + four alerts + wind = 18, excluding intro voice. High-frequency waves use native polyphony and wall-clock throttling, not sim time. The source asset README warns about Behemoth bass; start with gain only and document measurements/limitations. If source regeneration is needed, open a separate sound task, not hidden extra scope here. Automated audio capture cannot certify subjective listening quality; the Linear owner-listening sentence is treated as optional follow-up, not an implementation acceptance gate.
