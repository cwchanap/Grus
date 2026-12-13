# HPA-1354 — Play the new sounds in game: implementation plan

**Status:** Draft, docs only. Implement and verify on this same PR.  
**Design:** [HPA-1354 spec](../specs/2026-12-12-hpa-1354-play-new-sounds-design.md)  
**Ticket:** [HPA-1354](https://linear.app/cwchanap/issue/HPA-1354/play-the-new-sounds-in-game)

## 0. Baseline and environment

- [ ] Confirm branch includes #47 and all 18 audio targets, including 15 added pointers and sidecars; check catalogue names and cue paths. Restore DVC data using AGENTS.md (uv, Python 3.12, requirements-dvc.txt, clean checkout or configured remote); verify dvc status --json -R godot/assets is {} and every expected OGG exists. Do not commit audio bytes, modify pointers or expose credentials. If restore fails, report the actual missing objects/permissions rather than adding fallback audio.
- [ ] Build the pinned Rust 1.95.0 / Godot 4.7.2 project following AGENTS.md, stage/re-sign the extension where applicable, then godot --headless --path godot --import. Record base screenshots of the current HUD, combat, warning and Result on a rendered desktop build if feasible. Read existing CI timeouts and success markers; no new workflow or scene needed.
- [ ] Search all tracked scripts/docs for generic_blip, play_hit_cue and _make_blip; identify live references vs historical design prose. Current combat lifecycle smoke has the old blip telemetry leg and a manual event observer followed by a controller-only drain assertion. Preserve that distinction.

## 1. CombatFx: table and routing, tests first

Files: godot/scripts/combat_fx.gd and godot/scripts/combat_lifecycle_smoke_test.gd.

- [ ] Replace _cue_telemetry_leg and _blip_cue_count with a cue-id-based counter and independent expected cue/route inventory. Assert exact 18 players with OGG stream, exact 9 attack + 4 death mappings, expected polyphony, unique resources, non-looping one-shots and looping wind; no generic_blip. Add focused route checks for every supported kind, including separate building/unit routes, and silent unknown/Worker/friendly/building deaths. Confirm old behavior fails new checks.
- [ ] Expand CUES using design table, all preload paths, volume and max_polyphony. Remove fallback and procedural sound helpers; ensure _ready builds only the 18 native players and retains explicit wind loop. No extra assets, mixer nodes or scene changes.
- [ ] Use explicit small attack/death routing helpers, known missing mapping/player -> push_error. Combat only: same cue repeated within 150 ms -> dropped; different cue -> accepted; after >=150 ms -> accepted. Test counts before/after, native polyphony, and clear_all resets immediate combat eligibility. For edge cues, demonstrate two legitimate immediate calls are not rejected by throttle; controller owns deduplication. Do not assert headless audio hardware output.
- [ ] Keep cleanup/stop_and_drain/_exit_tree handling every player; normalize paused state on reset, preserve audio-drain bookkeeping. Verify no regression to existing shutdown path.

## 2. Controller: route actual combat, preserve visuals and fog

Files: godot/scripts/battlefield_controller.gd, godot/scripts/combat_lifecycle_smoke_test.gd, godot/scripts/defenses_smoke_test.gd.

- [ ] Reuse _index_views and _previous_unit_kinds. In _dispatch_combat_event, resolve only positive presentable attacker IDs using current maps and payload type; route to CombatFx. Route death only for killed unit, current then previous kind, and only alien kinds. Keep existing spawn_tracer, spawn_hit, spawn_death, action pose, corpse and minimap code.
- [ ] Add focused dispatch probes through the production dispatch path using real view metadata or narrowly scoped test-only map entries restored afterwards. Cover unit/building ID collision, scrubbed ID 0 despite populated kind maps, unknown ID, noncombat Worker, friendly and building kill, previous-only alien kill, non-kill, supported kinds. Count attack/death separately (clear between probes so throttling cannot mask a failure); assert hit/death visuals still appear. Do not introduce bridge hooks or new smoke scene.
- [ ] Replace observer_forwarded_blips assertion in combat lifecycle smoke with independent count baseline after the manual drain observer, then a positive Guard/visible attack delta via the real frame drain. Preserve actual crystal credit/pose/corpse tests. Defenses smoke retains real GunTurret + Swarmer death assertions; extend real alien attack check only where visible and deterministic, not hidden enemy attacks.
- [ ] Run combat and defenses smoke, require actual success markers and exit zero. Search executable code/tests again; no generic_blip, play_hit_cue or _make_blip references remain.

## 3. Controller: wave, cold, session, wind

Files: battlefield_controller.gd; wave_smoke_test.gd, economy_smoke_test.gd, combat_lifecycle_smoke_test.gd; smoke_test.gd only if wind regression needs coverage.

- [ ] Share existing economy/wave snapshots from _refresh_hud with _refresh_audio_edges (or equivalent small helper). Keep HUD display predicates and timing. Implement _horn_wave and _was_cold with phase rules in spec; advance empty/cold state even outside Playing. Do not poll bridge twice. Guard all playback during shutdown.
- [ ] Extend _refresh_session Result entry to play the right stinger after draining the settle tick. Existing overlay and input locks unchanged. Distinct players allow killing blow and stinger together. Reconcile _wind_phase each frame while not shutting down, retain synchronous intro handoff; preserve existing pause/intro regressions.
- [ ] Verify direct bridge reset/restart paths: current controller feedback Ready revision may call clear_all, so take fresh settled count baseline; explicit controller epoch if needed for reset+start collapsed into a frame, no reset logic hidden in CombatFx. Do not use previous-match view IDs or lose a legitimate new wave/cold edge.
- [ ] Wave smoke: attach assertions to its live first incoming North warning and repeated frames, pause/resume during the warning, and next quiet/rearm. Use existing copied snapshot probes for multi-zone and two rapid announcements if a second live wave would extend CI time excessively; production edge helper consumes those copies, no sim mutation. Assert exact +1 per announcement and zero duplicates, direct reset/restart rearm. Keep live warning visual checks.
- [ ] Economy smoke: attach before/after counts to existing full-warm, actual cold and recovery legs; repeated cold and pause/resume are zero deltas; second real or controlled snapshot cold edge adds exactly one. Exercise cold observed outside Playing then Resume (no delayed cue), direct reset to warm and re-entry. Keep existing heat HUD and economy invariants.
- [ ] Combat lifecycle smoke: before actual defeat and existing research-victory leg, snapshot both stinger counts; await controller processing of Result, exact +1 for winner and unchanged other, settle-tick visuals/cue retained where present, no repeats across frames. For restart, verify all players stopped/no stale one-shots and counts cleared on actual Ready cleanup; re-entering same result in a fresh match can play again. Avoid waiting for new full-length journeys when the smoke already covers them. Use count delta after controller settled, never assume direct bridge call clears counts synchronously.
- [ ] Run touched smokes and existing story/shutdown tests. Keep 20x accelerated smoke budgets; exact counts only for snapshot-deduplicated warnings/outcomes, positive combat deltas. If focused synthetic probes needed, keep them small and alongside real gameplay legs, not a substitute.

## 4. Verification matrix and evidence

Use the repo's actual workflow rather than creating another CI path.

| Check | Required result |
| --- | --- |
| DVC checkout/status and Godot import | 18 valid OGG streams and no missing import/preload |
| Seven Godot smokes | smoke_test, reset_test, economy_smoke_test, combat_lifecycle_smoke_test, wave_smoke_test, defenses_smoke_test, underground_smoke_test: exact CI marker, timeout, exit 0; non-e2e extension staged |
| Shutdown audio | Existing scripts/shutdown_audio_test.sh and scripts/shutdown_audio_runner_test.sh as documented, clean quit and no regression; exercise multiple cue players if needed through existing test scene |
| Exported bridge smoke | CI's smoke-entry export, strict marker and exit zero |
| Exported game bevy-e2e | Actual Linux x86_64 e2e export with e2e extension; GRUS_E2E_BINARY set; cargo test -p grus-godot --features e2e --test e2e_boot --locked -- --test-threads=1, not the skip path |
| Hosted CI | All required lint, Rust tests, 90% sim coverage, seven smokes, exports/e2e and existing benchmark green; no timeout inflation to hide regressions |
| Rendered MCP acceptance | One platform (Godot MCP or desktop/game MCP in the implementation environment); real input and visual/audio evidence below |

### MCP journey (real app; no human acceptance)

- [ ] Restore/build/render at 1280x720 or normal desktop resolution. With MCP click Start (skip intro after observing wind starts if applicable), verify Playing and unchanged HUD/selection controls. Keep a real normal-speed combat window (do not claim a 20x run is the audio mix); approach first wave using existing supported sim-speed controls if necessary, set 1x before warning/combat capture. Use gather/build/train/selection inputs and the existing fixture, not a new debug feature.
- [ ] Observe warning, real attacker hit and alien death, warm -> cold -> recovered, pause/resume within warning or cold, defeat, restart, and another valid warning. Use the existing research-victory journey/checkpoint for victory rather than waiting another full match at 1x; record actual phase and cue count deltas. Verify wind intro handoff, pause/unpause, stop in Result, no stale one-shot after restart, and quit. Use available MCP inspector/log capture to correlate events/snapshot and cue telemetry; if the MCP lacks inspection use existing smoke assertions as supporting evidence, not a claim that it inspected private state.
- [ ] Capture real screenshots in warning/combat/cold/Result and compare to base screenshots: same Frostline HUD, icons/labels, tracer/hit/corpse effects, minimap pings, outcome overlay and readable composition. No mockup attached to this issue; no new screen layout expected. Save/link evidence outside committed binaries (CI artifact or PR links).
- [ ] Capture real non-Dummy audio on the same run if available (OS loopback or test-only capture, no shipping bus/framework). Inspect waveform/peaks and non-silent windows aligned with warning/combat/cold/Result telemetry; ensure wind does not restart over intro or resume, no repeated warnings/stingers, and mix does not clip. Inspect Behemoth attack/death frequency/level using the restored asset and any observed event; gain adjustments in CUES only. Capture availability and subjective audibility limits must be reported; no human sign-off requirement and no claims that telemetry proves hearing. If audio/MCP cannot run, leave that acceptance check explicitly blocked, not falsely checked.
- [ ] Record platform, renderer, speed, commands, CI run URL, cue count evidence, screenshots, audio evidence or blockers in PR description. Only mark acceptance complete when the automated evidence is actually available. No new sound/art work; if source deficiency remains, record a separate sound-ticket recommendation.

## 5. Ship

- [ ] Self-review scope against HPA-1354 and HPA-269 routing contract; only code/smoke changes plus the two planning documents, no sim/bridge or binary asset churn. Keep one PR, no separate implementation PR. Document mix values and any limitations, CI status, and MCP evidence. Mark draft ready only after the implementation acceptance above is met; the owner listening note is optional feedback, not an acceptance criterion.
