# HPA-1354 — Play the new sounds in game: implementation plan

**Status:** Draft, docs only. Implement on this same PR.
**Design:** [HPA-1354 spec](../specs/2026-12-12-hpa-1354-play-new-sounds-design.md)
**Ticket:** [HPA-1354](https://linear.app/cwchanap/issue/HPA-1354/play-the-new-sounds-in-game)

The spec owns the cue table, routing and phase semantics. Keep this checklist small; use the existing smokes and CI workflow rather than new harnesses.

## 1. Prepare

- [ ] Confirm #47 assets on branch. Restore DVC assets with AGENTS.md (uv, Python 3.12, pinned requirements); require clean DVC status and all 18 OGGs. Build/stage extension, import with pinned Godot. Report missing objects/credentials, never add fallbacks or commit restored audio.
- [ ] Search live scripts for generic_blip, play_hit_cue and _make_blip. Read existing cue telemetry and journey checks; keep historical docs intact.

## 2. Wire the audio

- [ ] In `godot/scripts/combat_fx.gd`, replace the blip/fallback with the spec's 18 preloads; native players/polyphony, explicit wind loop and ATTACK_CUES/DEATH_CUES. Assert route values exist; combat throttle only (alert rows opt out), preserve cleanup and drain. Add the tiny winner-to-cue helper. No new assets or audio infrastructure.
- [ ] In `battlefield_controller.gd`, use positive typed attacker IDs and current maps, killed unit current/previous kind, and the route tables; unchanged visual dispatch and fog policy. Share HUD snapshots for two boolean rising-edge checks. Play Result helper after existing first-Result drain; reconcile wind per frame with shutdown/intro guards. Use existing reset cleanup; no new epoch or extra polling.
- [ ] In `combat_lifecycle_smoke_test.gd` retarget _cue_telemetry_leg: 18 preloaded unique OGGs, correct route IDs, polyphony, loop, catalogue damage-kind coverage + four aliens, no noncombat mapping. Retarget throttle/clear_all assertions to Guard; verify alert opt-out and both winner mappings (including invalid winner silence); clear telemetry before real journey. No private map injection.
- [ ] Replace manual-observer blip baseline with positive post-observer Guard/visible attack delta. Assert actual defeat +1 and no repeat/other stinger, clean restart; keep existing real turret/Swarmer checks in defenses smoke. Victory HUD variant probe is not a real victory; use helper checks above, not a new full-match win.
- [ ] Add wave horn deltas around existing live warning, pause/resume and quiet/reset, and freeze deltas around the economy smoke's warm/cold/recovery leg. Reuse existing snapshots; keep visual/input/fog checks. Preserve intro, wind and shutdown regressions; one small reset+start wind assertion if needed. No new smoke scene.

## 3. Verify and ship

- [ ] Run touched smokes and existing shutdown audio checks locally, following AGENTS.md. Require hosted CI green for all seven smoke markers/clean exits, Rust/lint/coverage, benchmark and both exported-build gates (bevy-e2e must actually run). CI owns Linux-specific exports; do not create duplicate local platform gates or inflate timeouts.
- [ ] One short desktop MCP gameplay check: Start/skip intro, live warning/combat sample at normal speed, pause/resume/restart where practical; screenshot visual regression check against existing HUD/FX (no mockup). Record MCP screenshot and observed gameplay, use smoke deltas for detailed correctness. Optional audio capture only if already supported, no capture rig or human gate; report any unavailable evidence explicitly.
- [ ] Review final scope, document cue mix values, limitations (especially Behemoth), CI/MCP evidence and blockers. If an asset needs regeneration, separate ticket. Keep this draft as the only implementation PR; no code has been implemented by these planning docs.
