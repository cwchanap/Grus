# HPA-1350 — Camera controls and 2× closer view

Linear: [HPA-1350](https://linear.app/cwchanap/issue/HPA-1350/camera-right-drag-and-wasd-pan-2-closer-view) (boards D and A).
Plan: [implementation plan](../plans/2026-12-05-hpa-1350-camera-controls.md)

## Context and scope

HPA-1349 is merged (#41, merge a3d0e1c); its scene-authored City/Defense menus and six order tiles are the starting point. No open PR competes for the controller. HPA-1351 (larger map) follows, HPA-1352 follows the map. Keep the 128×96 sim fixture, world-unit sprite dimensions, fixed -54° camera angle, existing camera transform, Godot/bridge boundaries, map clamp and build-menu layout. No Rust, new assets, input framework, map resizing, balance or platform-specific work.

## Player contract

| Input | Result |
| --- | --- |
| World right-button press | Begin a potential gesture; no gameplay dispatch yet. |
| World-origin right-button travel reaching 6 logical viewport pixels | Latch drag until release; pan, never select or dispatch/consume a unit order. |
| World-origin right release, max displacement <6 px, over world | Exactly one existing contextual action at release position (move, gather, attack, resume construction, armed move/gather/attack-move/rally, or placement cancel). |
| WASD or arrows | Pan using existing zoom-relative speed (0.9 camera heights/sec per axis), same directions; same-axis aliases do not add speed. Opposing directions cancel. |
| Q | Existing attack-move arming semantics; next short right-click targets ground. |
| E | Existing immediate Stop semantics. |
| Wheel | Zoom centered on the same view, default 27 instead of 54. |
| Middle drag, screen edge, minimap | Existing behavior, including middle-drag direction, map-edge keyboard clamp, minimap recenter and no gameplay command. |

Right-click is allowed to cancel placement as today, on release. A right drag while placement is armed pans and preserves that mode/preview; left placement and the existing middle-drag-while-placing behavior stay unchanged. A drag while an order is armed likewise leaves it armed. No A/S order aliases. Escape retains drawer > placement > armed order > submenu > pause/resume routing. Q/E use the existing non-echo key route, including with relevant buttons focused; don't intercept Tab, Ctrl-number groups, GUI activation, or arrow focus behavior.

## Gesture ownership

Use the existing controller, not a new input manager. A right press must reach world `_unhandled_input` to acquire the gesture. Track the initial viewport position, last position and a latched dragged flag. The 6-pixel threshold is the existing logical-pixel convention used by left drag; use distance from press and check both motion and release, never cumulative path length. Once exceeded, pan the accumulated displacement on the crossing event and then incremental motion, even if the pointer returns near its origin. Use the same `_pan_camera` screen-to-world conversion as middle drag; reset interpolation for new right-drag moves so picking and rendered framing agree. Retain existing direct-drag bounds semantics (no change to the keyboard/edge ground-center clamp or deliberate middle-drag edge capture). Suppress edge scrolling while a right gesture is active; no new edge rule otherwise.

Godot GUI filtering must remain the boundary for world clicks. Handle motion of a captured right gesture and observe its release in the early `_input` route so release over a STOP control cannot leave a stale press. A drag release is consumed and does not become a click. A short release clears the gesture immediately and is eligible for dispatch only if that same release reaches `_unhandled_input`; use a one-event candidate cleared at the next input event (or equivalent simple one-event handoff), never a delayed click. A press on HUD, drawer, minimap, start/intro or Result never acquires a world gesture. Release over HUD cannot issue a command. Captured drag crossing a HUD can finish panning but must not activate GUI or leak a world click. If release arrives with displacement >=6 without motion, latch drag and apply remaining displacement, never dispatch. Do not depend exclusively on polling Input mouse-button state because existing smokes use Viewport.push_input.

Use a single camera eligibility predicate (Playing or Paused, not shutting down, not intro); preserve existing GUI consumption. Cancel captured right gestures on focus loss, phase transition/reset and shutdown, ignoring orphan releases; don't issue gameplay while Paused. Apply the phase gate to wheel and world drag as well as held pan; keep minimap's existing UI gate. Start/intro/Result do not drift. Pause still permits deliberate camera inspection. While right-panning in placement, refresh the ghost on motion and the following settled frame via the existing camera/preview refresh mechanism; no preview revalidation every idle frame. Keep left selection independent; do not turn a simultaneous left/right input into a placement or command via a synthetic click.

## Zoom and framing

Scene Camera3D size = 27.0, same position, rotation, projection. At 1920×1080 an orthographic vertical span of 27 gives 40 px/world unit instead of 20 (worker artwork roughly 76 vs 38 px). The camera footprint is roughly 48×33 ground cells, not a sim/world rescale. No sprite dimension/texture changes. Preserve viewport aspect/content scale and HUD geometry.

Proposed explicit wheel stops (one constant array, adjacent step, clamped endpoints): 12, 15, 18, 21, 24, 27, 33, 39, 45, 54, 63, 72, 84, 96, 108, 120. This keeps finer control at close zoom, old 54/72 framing and far overview reachable, and reversibility at endpoints. Choose the next strictly larger/smaller stop even from a non-stop test value; no persisted zoom state. Use the ladder length in bounded smoke-helper loops instead of magic 16. Confirm all wide journeys still work at 120; don't change fixture geometry or sim parameters to accommodate them. Keep the initial authored size in the scene; test 27 explicitly. No new preference/reset-camera feature; preserve existing restart framing behavior except invalidating gestures.

## HUD

In `main.tscn`, retain all six OrderGrid button paths and current theme. Add small noninteractive scene-authored Q and E badges on AttackMoveButton and StopButton and Esc on CancelButton to match board A's existing control cues. Position clear of icon, label and focus ring; mouse_filter IGNORE; accessible button name/tooltip conveys shortcut. Do not repurpose A-Move action label (A is abbreviation, not shortcut). Update tooltip strings to Q/E, ControlsLabel BBCode including existing image alt tags: Q then right click, E stop, WASD/arrows, right/middle drag, wheel and minimap. README controls and smoke guide reflect release semantics. Keep menu state, focus, prices, icons and root/submenu behavior intact.

## Verification contract

Real existing Godot smokes prove command dispatch and outcomes with actual input, including threshold boundary, press-only no command, same-release once, release on HUD, drag back to origin, phase/focus cancellation, armed-order/placement preservation, and movement/gather/attack/resume/stop via authoritative snapshots. Preserve existing selection, fog, construction, menu and lifecycle assertions. At default 27 prove visible/clickable starting core and workers (adjust via real pan if needed rather than changing fixture); distinguish old wide-coverage requirements from new intentional tighter view. At restored wide size 54 preserve six safe-source and corridor/HUD clearance probes, use real pan/zoom to reach distant targets, prove actual gather source IDs. Don't silently drop inaccessible-target checks.

Use pinned Godot 4.7.1 actual renderer via Godot/desktop MCP on one platform and existing smoke capture helper. Compare 1920×1080 default 27 capture to Linear board D and visible order badges/layout to board A (ignore yellow annotations). Capture matching size-54 reference with same camera center and no selection, then return to 27; ratio ~2× projected world geometry, unchanged HUD. Review the actual boards during implementation; this planning pass used their ticket captions, not the image pixels. All seven headless smokes, shutdown journey, hosted CI and non-skipped Linux exported-build E2E pass. Record MCP invocation, versions, actual images and parity verdict as PR evidence; no human approval gate. No screenshots/logs committed. If a matching MCP runner or renderer is unavailable, report the gate as incomplete and keep draft (previous #41 reported 4.7.2 launcher mismatch; CLI is not equivalent). No implementation in this planning commit.
