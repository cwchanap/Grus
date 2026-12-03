# HPA-1349 — Build menu with submenus

Status: proposed design; implementation and verification pending.
Linear: [HPA-1349](https://linear.app/cwchanap/issue/HPA-1349/build-menu-with-submenus).
Base: main after HPA-1348 ([#40](https://github.com/cwchanap/Grus/pull/40), inspected revision c0d3af6a61bfde43d6c047b59c3672a5bb24f92e). Use one draft PR for this spec, plan and eventual implementation.

## 1. Goal and boundaries

Replace the nine permanently visible build tiles with scene-authored City and Defense submenus. Keep the Frostline visual language, the existing top order row and selection-independent placement introduced by HPA-1348. Reduce the command panel from 310 to 200 logical pixels high, aligned with the selection panel. Reuse existing building icons and the action-tile scene. No new assets, gameplay rules, Rust catalogue/simulation/bridge changes, or generalized menu framework. HPA-1350 owns Q/E/Esc badges, camera zoom and controls; HPA-1206 owns construction presentation. HPA-1350 is blocked by this ticket.

## 2. Player-facing design

| Row state | Visible tiles (left to right) |
| --- | --- |
| Root / nothing selected | City, Defense; unused space reserved |
| Root / completed friendly Research Center | City, Defense, Worker |
| Root / completed friendly Barracks | City, Defense, Guard, Rifleman |
| City | Back, Bunkhouse, Depot, Barracks, Coal Furnace |
| Defense | Back, Wall, Gate, Gun Turret, Flame Tower, Crystal Lance |

Root with a producer uses the same row, not a third row or an overlapping panel. Keep category navigation available while a producer is selected; use the right-hand space of the root row for eligible training tiles, and hide training tiles while a submenu is open. This is a proposed clarification of the ticket's shared-row requirement: it preserves the ability to build with any selection from HPA-1348 and keeps training one click away from the root. A player uses Back/Esc to return to the training row. Incomplete/hostile/non-producer buildings and unit selections expose no train tiles. Training and queue handling remain catalogue/bridge-driven.

The existing six circular order buttons stay in their row. The category and submenu rows replace only the old BuildGrid and TrainGrid vertical stack. Use a small BUILD / CITY or BUILD / DEFENSE heading matching the ticket boards (root BUILD). Category tiles carry visible City/Defense text, existing building icons and a directional affordance, not a cost or a research threshold. Back is the first tile with a clear back affordance and label; no price. Do not introduce new art or key bindings.

### Visual reference and dimensions

Use the two embedded Linear mockups `board_a_build_menu.png` and `board_b_defense_submenu.png` (viewed during planning). Board A is root with two wide category tiles and spare space; Board B is six Defense tiles with Back first and Gun Turret armed. The yellow callouts/pins are annotations; the closer camera and Q/E/Esc badges are deliberately HPA-1350, not acceptance for this change. Compare the command card's position, one-row hierarchy, silhouettes, spacing, price labels, pressed cyan frame and selection-panel alignment, not the unrelated battlefield scale.

At the 1280×720 design viewport keep the existing right/bottom anchors, x offsets -544/-8 and bottom -10; set top -210 to match SelectionPanel. The panel is 536×200, with 512 logical pixels available between 12px insets. Existing action_tile.tscn minimum 96×72 cannot fit six tiles (6×96 + 5×6 = 606). Scope the compact size override to command-panel tile instances (proposed 80×72 with 6px gaps = 510); do not shrink drawer/shared tile consumers. Two roughly 160px category tiles and up to two 80px train tiles plus gaps fit within the same width. Use scene-authored containers, with row height/positions adjusted to fit heading, existing orders and bottom tile row inside the 200px card. Keep the 1280×720 canvas scaling and confirm at 1920×1080. Retain clear focus, cost readability, locked/affordability/armed visuals and existing HUD hit shields. No overlay over minimap, selection panel, command status or underground drawer.

## 3. Interaction contract

- Navigation is UI-only; City/Defense opens the chosen submenu (without issuing a command or changing selection). Category tiles and Back are not build kinds. Actual build tiles continue to use `_on_build_pressed(kind)` and existing previews, queued request generation, typed verdicts and cost checks. Affordability remains a hint, not a client-side rejection; research locks remain disabled until unlocked.
- Successful normal placement clears only the placement kind/ghost, not the submenu. Wall/Gate stay armed for repeated placements, as on main. Rejected placement preserves the existing retry behavior. Right-click or Cancel clears targeting only; submenu stays. Opening a submenu does not arm an order. Selection/control-group changes must not implicitly dismiss the submenu or clear placement. The same category remains visible if a new producer is selected; root training visibility derives from the latest selection when returning.
- Explicit Back returns directly to root and cancels active placement through `_cancel_placement()` so a hidden build tile never leaves an invisible targeting mode or stale ghost. A visible armed order may remain armed; order row is unchanged. Back does not queue a command or change selection. Return keyboard focus to the category just exited; opening a row moves focus to a visible control (Back or first eligible tile). Focus never moves to hidden sibling rows. Focus and armed state remain independent.
- During Playing, Escape consumes exactly one layer: (1) cancel placement; (2) disarm order; (3) return from submenu to root; (4) pause. The underground drawer has higher priority in its existing `_input` path (close only and mark handled). Story intro keeps its existing input behavior. Handle only non-echo presses; focused category/build/order controls must not swallow the Escape path or accidentally trigger a second layer. Preserve normal paused Escape/resume behavior: if Pause is clicked directly while a submenu is open, retain its state/placement as on main, block menu interaction until resumed, and do not require closing a submenu to resume. Existing active placement cancellation has priority. Start/Result/restart reset menu to root, clear any stale menu focus; the existing restart path resets placement, order and selections. Keep the Result overlay hiding the command panel. No change to right-click targeting, existing A/S keyboard shortcuts, Tab behavior or pause simulation.
- While changing rows, hidden controls cannot receive focus or clicks. Keep GUI mouse filtering so tile/blank card clicks never reach world selection, ghost placement, or orders. Navigation never mutates feedback revision or pending placement results. Back/arming reuse the existing generation invalidation so delayed old verdicts cannot clear a newer placement or reopen a menu.

## 4. Implementation ownership

`godot/scenes/main.tscn` declares CategoryRow (with root category tiles and TrainGrid sharing its line), CityRow and DefenseRow (each Back + build tile instances), heading and layout. Use a single kind metadata on each real build tile, keep separate category/back metadata or direct node references. Each submenu adds one scene row and category tile; no catalogue categories, data-driven factory, recursive menu stack, or duplicate copies of the same building tile. Preserve the six order buttons and their paths. Keep the existing TrainGrid node name (update its path wherever reparented).

`godot/scripts/battlefield_controller.gd` owns one small local menu state (root/city/defense), alongside the existing `_placement_kind` and `_armed_order`. Connect navigation and build buttons in _ready, iterating both scene-authored submenu rows. One setter switches state, calls the HUD render method and handles focus on real transitions. Esc checks this state after the existing placement/order branches, before pause while Playing; reset on restart/Start/Result. Do not modify the authoritative placement request/result flow.

`godot/scripts/frostline_hud.gd` renders row visibility and headings from controller menu state; the existing producer projection continues to filter the training children. Cache the authored real build buttons once from the two rows and use that collection in `_build_common_tiles`, `refresh_build_placement`, `_refresh_affordability` and `refresh_research_controls`; include hidden rows so a newly opened row has current state, but skip navigation tiles. Preserve the existing producer/queue projection, catalogue costs/tooltips/accessible names, disabled lock art and CommandTile/UnaffordableTile variants. Avoid reassigning row visibility or keyboard focus every frame; no bridge calls for menu state. Keep the HUD presentation-only (no gameplay commands).

## 5. Acceptance

The [implementation plan](../plans/2026-12-02-hpa-1349-build-menu-submenus.md) details the test matrix. Required gates:

- All nine kinds reachable through real category and tile clicks, including observing the two research locks and clicking them once unlocked. Real no-selection placement reaches a paid authoritative site; repeat Wall/Gate, refusal/retry, normal placement, selection changes, and stale result protections retain #40 behavior. Navigation/back/focus/locked clicks do not issue gameplay commands.
- Real focused Esc input verifies drawer > placement > order > submenu > pause, one step per press, then normal resume; Back exits without invisible placement. Producer training filters/queue, command order row, restart/Result and hidden-control shielding remain functional.
- Agent-driven MCP E2E on one desktop target: launch the actual game, drive Start/Skip and real inputs, inspect live UI and sim verdict/site via read-only probes where useful; compare captured 1280×720 and 1920×1080 root/Defense-armed frames to Boards A/B, excluding their annotated pins and camera-ticket changes. Capture City and both producer root states for additional verification. Verify card heights, no clipping/overlap, six Defense tiles, readable prices, contrast, pressed vs focused distinction and no hidden input leakage. No human/native-platform sign-off.
- All seven existing Godot smokes, exported-build E2E with a real binary (not skip), and hosted CI pass. Existing Rust tests/coverage stay green through CI, no new sim coverage required for a presentation-only change.
- One PR; implement and verify on the same branch. Evidence includes actual resolution, commit, command/exit status and visual comparison notes; upload screenshots as PR/CI artifacts rather than committing large generated captures.
