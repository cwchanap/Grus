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
| World-origin right release, max displacement <6 px | Exactly one existing contextual action at the press position (move, gather, attack, resume construction, armed move/gather/attack-move/rally, or placement cancel). |
| WASD or arrows | Pan using existing zoom-relative speed (0.9 camera heights/sec per axis), same directions; same-axis aliases do not add speed. Opposing directions cancel. |
| Q | Existing attack-move arming semantics; next short right-click targets ground. |
| E | Existing immediate Stop semantics. |
| Wheel | Zoom centered on the same view, default 27 instead of 54. |
| Middle drag, screen edge, minimap | Existing behavior, including middle-drag direction, map-edge keyboard clamp, minimap recenter and no gameplay command. |

Right-click is allowed to cancel placement as today, on release. A right drag while placement is armed pans and preserves that mode/preview; left placement and the existing middle-drag-while-placing behavior stay unchanged. A drag while an order is armed likewise leaves it armed. No A/S order aliases. Escape retains drawer > placement > armed order > submenu > pause/resume routing. Q/E use the existing non-echo key route, including with relevant buttons focused; don't intercept Tab, Ctrl-number groups, GUI activation, or arrow focus behavior.

## Gesture ownership

Reuse the left-drag pattern in `battlefield_controller.gd`, without a release observer, candidate handoff, GUI hit test or new input manager. The pinned [Godot 4.7.1 viewport source](https://github.com/godotengine/godot/blob/4.7.1-stable/scene/main/viewport.cpp#L1941-L2047) assigns GUI mouse focus at press; without GUI focus, a world-origin release reaches `_unhandled_input` even over a STOP Control. Therefore dispatch at the world press position, not the release position, after a short release. This intentional sub-6-pixel tolerance preserves the original world target; do not assume release routing proves the pointer is over the world.

- Acquire an active gesture only on a world right press in `_unhandled_input` while camera input is allowed. Store origin and a latched drag flag; no command on press.
- Observe motion only for an active right gesture in the existing `_input` handler, ahead of the placement-motion path. This small exception to all-unhandled routing is necessary because GUI STOP controls consume motion; a drag crossing a HUD card and returning to its origin must still latch and never issue an order. If the event lacks the right button mask, clear the gesture. Otherwise latch at >=6 logical viewport pixels from origin, pan accumulated displacement once at the threshold and then incremental motion through `_pan_camera`. Do not double-handle that motion in `_unhandled_input`. No release observer or cross-handler candidate.
- In `_unhandled_input`, on right release clear the active gesture first; if it was active, never latched and the release is <6 px from origin, call existing `_issue_context_command(origin)`. A long release without motion just cancels (no synthetic pan or order). A HUD-origin press never acquires a gesture. Preserve GUI routing; no special hit-testing.
- Extract the existing Playing/Paused and not-shutting-down condition into `_camera_input_allowed()`, used by continuous pan and new right gesture only. Intro is already Start. Leave wheel, middle drag, minimap and existing direct-drag bounds unchanged. Keep the existing `_playing()` command guard. Suppress edge pan when right is held alongside existing middle-button check. Clear gesture on reset, phase transition and shutdown; missing-mask motion clears a lost release. Use event masks rather than global polling for gesture recognition. No separate focus lifecycle framework.
- Share `_pan_camera` between both drags, resetting physics interpolation on actual movement and setting one moved-since-last-process flag. In `_process`, evaluate `_scroll_camera(delta)` first, combine with the flag, clear it, and reuse existing scrolled/_scrolled_last_frame preview refresh. Preserve middle drag's existing placement precedence and keyboard/edge clamp. No extra per-idle preview work.

## Zoom and framing

Scene Camera3D size = 27.0, same position, rotation, projection. At 1920×1080 an orthographic vertical span of 27 gives 40 px/world unit instead of 20 (worker artwork roughly 76 vs 38 px). The camera footprint is roughly 48×33 ground cells, not a sim/world rescale. No sprite dimension/texture changes. Preserve viewport aspect/content scale and HUD geometry.

Use the existing fixed-step clamp with MIN_CAMERA_SIZE = 18.0, ZOOM_STEP = 9.0, MAX_CAMERA_SIZE = 117.0. The authored 27, old 54 and prior 72 are exact reachable sizes, as are both endpoints. Keep existing wheel handlers; no array or non-stop-size policy. Derive bounded real-wheel smoke steps from the constants. Retain current restart framing behavior, no preferences or reset-camera feature.

## HUD

In `main.tscn`, retain all six OrderGrid button paths and current theme. Add small noninteractive scene-authored Q and E badges on AttackMoveButton and StopButton and Esc on CancelButton to match board A's existing control cues. Position clear of icon, label and focus ring; mouse_filter IGNORE; accessible button name/tooltip conveys shortcut. Do not repurpose A-Move action label (A is abbreviation, not shortcut). Update tooltip strings to Q/E, ControlsLabel BBCode including existing image alt tags: Q then right click, E stop, WASD/arrows, right/middle drag, wheel and minimap. README controls and smoke guide reflect release semantics. Keep menu state, focus, prices, icons and root/submenu behavior intact.

## Verification contract

Extend existing real-input smokes: 5 px click only dispatches once on release, exactly 6 px drag pans without selection/order/feedback changes, drag out and back (including crossing a HUD) stays latched, armed Q survives drag then short click consumes it, placement survives drag (ghost follows, no spend) and short click cancels, motion without right mask clears a pending gesture. Preserve existing selection, fog, construction, menu and lifecycle assertions and move/gather/attack/resume/stop outcomes. Test 27 framing only in main smoke (core and workers visible/clickable, Q/E/Esc badges). Reuse one two-way real-wheel helper to reach 54 for legacy wide-coverage legs and journeys that need it, preserving six safe-source and corridor/HUD clearance probes and authoritative gather source IDs; reuse default_view_clearance for zoom_until_visible. Keep prior 72 wide probes.

One renderer-backed main smoke on one desktop platform, driven by an available Godot/desktop/terminal MCP, using pinned Godot 4.7.1 and existing GRUS_CAPTURE_DIR + SmokeHelpers.capture_frame. MCP may invoke the pinned CLI with the capture environment; no dedicated Godot launcher requirement, duplicate replay or new harness. Capture one actual 1920×1080 image at initial size 27 and compare by agent against Linear board D closer half and board A key badges (ignore yellow annotations). The size assertion proves 2× orthographic scaling; size-54 comparison image is optional. Existing badge/geometry assertions verify layout. All seven headless smokes, existing shutdown journey, hosted CI and non-skipped exported Linux E2E pass. Record command/MCP evidence, versions, image/visual verdict and pass markers in the PR; no human acceptance or committed captures. If no compatible MCP execution is available, report the gap, not a fabricated pass. Prior #41's dedicated launcher was 4.7.2 and could not set the capture environment; use an available alternative MCP rather than waiving the project-level gate. Original board captions, not pixels, were reviewed in planning.

## Review decisions

Accept the six-finding review's routing correction, shared pan path, simpler zoom constants, wide-framing smoke setup, unchanged legacy wheel/middle/minimap phase behavior, and reduced visual matrix. Retain project-required MCP E2E and mockup parity, but allow MCP-orchestrated pinned CLI and a single capture/renderer journey. Captured motion is observed early solely to preserve the latched threshold across HUD controls; releases remain entirely unhandled-path, with no candidate. No implementation in this planning revision.
