# HPA-1349 — Build menu with submenus

Status: proposed design; implementation and verification pending.
Linear: [HPA-1349](https://linear.app/cwchanap/issue/HPA-1349/build-menu-with-submenus).
Base: main after HPA-1348 ([#40](https://github.com/cwchanap/Grus/pull/40), inspected revision c0d3af6a61bfde43d6c047b59c3672a5bb24f92e). Use one draft PR for spec, plan and implementation.

## 1. Goal and boundaries

Replace nine permanently visible build tiles with scene-authored City and Defense categories. Keep Frostline, the six existing orders, and selection-independent placement from HPA-1348. Reduce command panel height from 310 to 200 logical pixels, aligned with SelectionPanel. No new assets, gameplay rules, Rust catalogue/simulation/bridge changes, or generalized menu framework. HPA-1350 owns Q/E/Esc badges, camera zoom and controls; HPA-1206 owns construction presentation. HPA-1350 is blocked by this ticket.

## 2. Player-facing design

| Row state | Visible tiles (left to right) |
| --- | --- |
| Root / nothing selected | City, Defense; unused space reserved |
| Root / completed friendly Research Center | City, Defense, Worker |
| Root / completed friendly Barracks | City, Defense, Guard, Rifleman |
| City | Back, Bunkhouse, Depot, Barracks, Coal Furnace |
| Defense | Back, Wall, Gate, Gun Turret, Flame Tower, Crystal Lance |

Root with a producer uses the same row, not a third row or overlapping panel. Keep category navigation available with any selection; eligible training controls occupy remaining root space. Training is hidden when a submenu is open and visible again on Back/Esc according to current selection. Incomplete/hostile/non-producer buildings and unit selections expose no training controls. Preserve catalogue-derived training and queues.

Keep the existing six circular order buttons. A small BUILD / CITY or BUILD / DEFENSE heading matches the ticket boards (root BUILD). Category tiles carry visible City/Defense text, existing building icons and a directional affordance, not a cost or research threshold. Back has a clear label/affordance and no price. No new art or keys.

### Visual reference and dimensions

Use the two embedded Linear mockups `board_a_build_menu.png` and `board_b_defense_submenu.png` (viewed during planning). Board A is root with two wide category tiles and spare space; Board B shows Back first and Gun Turret armed. Yellow callouts/pins are annotations; the closer camera and Q/E/Esc badges are HPA-1350, not this ticket's parity scope.

At the 1280×720 logical viewport keep command panel x offsets -544/-8, bottom -10; top -210 matches SelectionPanel. Panel 536×200; lower row 512px wide between 12px insets. Use Back 52px plus 5×86px building tiles plus 5×6px gaps = 512px. Keep tile height 72px. In the scene the Back button and BuildGrid are direct siblings, separated by 6px; BuildGrid's 454px rect holds the five widest submenu entries. Category row uses two ~160px category tiles, at most two 86px train tiles and 6px gaps (510px). Category and submenu controls occupy the same lower region; no overlap with order row, other HUD or drawer.

Make the compact tile width and price-band changes once in `action_tile.tscn` (command tile instances; the drawer builds its own Button nodes). Narrow the price band's horizontal offsets 4→2 and content margins 3→1, leaving ~80px usable text width for an 86px tile. Preserve 15px price font and resource icons, dark price backing, 72px height, existing theme variations and focus styling. The widest two-price tower labels (Gun Turret, Flame Tower, Crystal Lance) are the reason not to use 80px tiles. These dimensions are a proposed starting point, not measured proof: confirm actual container minimums, glyph widths, icon separation and all prices using `SmokeHelpers.command_price_error` on settled, visible tiles. If needed adjust only row/gap/Back width or price insets without reducing font, removing prices or weakening assertions. Keep keyboard focus ring visible.

Preserve `canvas_items` / `expand` 1280×720 base scaling. Compare command-card placement, row hierarchy, spacing, prices, cyan armed state and selection-panel alignment at the two resolutions required by the ticket, excluding unrelated battlefield zoom. No separate 1080p layout.

## 3. Interaction contract

- Navigation is UI-only; City/Defense opens its submenu without issuing a command or changing selection. Category/Back are not catalogue build kinds. Build tiles continue to use `_on_build_pressed(kind)`, previews, request generations, typed verdicts and cost checks. Affordability is a hint, not a client-side rejection; research locks remain disabled until unlocked.
- Successful ordinary placement clears placement/ghost, not the submenu. Wall/Gate stay armed for repeated placements; rejected placement retains retry. Right-click or Cancel clears targeting only. Selection/control-group changes do not dismiss submenu or clear placement. Selecting a producer while open does not hide that submenu; on Back, training shows the current eligible producer.
- Back returns to root and cancels active placement through `_cancel_placement()`, preventing hidden targeting or stale ghost. It leaves any visible armed order alone, changes no selection and issues no command. Restore focus to originating category; entering focuses Back (always enabled). Hidden controls naturally leave focus/input routing; assert this rather than introducing a second input guard.
- During Playing, Esc consumes one layer: cancel placement, disarm order, close submenu, pause. Drawer-first Esc remains in the existing `_input` path; story intro retains current handling. Add a Playing-and-submenu branch in `_handle_key` after placement/order and before pause, not a new Escape route. Existing real focused order/build clicks already exercise this route. Preserve non-echo handling. Paused Esc uses the existing cancel/resume branches, not the submenu branch. Direct Pause preserves category and existing targeting behavior. Navigation is harmless in Paused; do not add disabled state or a Playing-only navigation guard. Keep existing Start/Result lifecycle and reset menu on entering Start/Result and restart. Start's decorative backdrop is mouse-ignoring and the command panel is only hidden on Result; suppress navigation in Start/Result so an early click cannot leave a new match in a submenu. This is a narrow lifecycle check, not a pause gate. Keep existing gameplay command guards. Do not change right-click targeting, A/S, Tab or simulation pause.
- Category switches never dispatch commands or alter feedback revision. Back/arming use existing placement-generation invalidation. Delayed old results cannot clear newer targeting. Existing HUD card shields world selection/placement/orders.

## 4. Implementation ownership

`godot/scenes/main.tscn`: keep `HUD/CommandPanel/BuildGrid` and all nine build tile paths as-is; change BuildGrid to an HBoxContainer, keep current child order, add `metadata/category = "city"|"defense"` to each tile. The current scene order already yields both required filtered orders. RootRow is a sibling containing City, Defense and TrainGrid; BackButton is a separate sibling beside BuildGrid. Root and submenu rows share the same lower region. Scene metadata is the single category assignment; adding a category requires a tile and metadata, not a new menu framework. Keep OrderGrid paths. `action_tile.tscn` owns compact tile dimensions and insets once. No cached flat collection, duplicate tiles, catalogue category data or legacy-path alias.

`godot/scripts/battlefield_controller.gd` owns one `_menu` (root/city/defense) next to existing placement/order state. Wire category and Back signals; preserve build and order loops, update TrainGrid reference once. A single transition helper renders the menu and moves focus on actual navigation; lifecycle resets do not grab hidden focus. Back uses `_cancel_placement()`. Preserve the placement request/verdict path.

`godot/scripts/frostline_hud.gd` renders heading, RootRow and Back/BuildGrid visibility, and filters each real BuildGrid button by category (root hides all). Hidden HBox children take no space. Existing build initialization, affordability, research lock and armed-state loops continue to iterate the one BuildGrid; no rewrite of the catalogue projections. `_set_train_producer` remains the sole writer of TrainGrid.visible; hiding its RootRow ancestor suppresses training without altering the producer state. No gameplay commands or new snapshot reads in HUD.

## 5. Acceptance

See the [implementation plan](../plans/2026-12-02-hpa-1349-build-menu-submenus.md).

- All nine kinds reachable through real category/tile clicks, including locked and subsequently unlocked advanced towers. Real no-selection placement reaches paid site; normal, repeated Wall/Gate and retry behavior retain #40 semantics. Category/Back/focus/locked clicks issue no gameplay commands.
- Focused Esc proves drawer > placement > order > submenu > pause, one step per press; normal resume, Back while armed, producer training/queue, session restart/Result and hidden-control shielding pass the existing real-input smokes.
- MCP E2E on one desktop target: execute/inspect the existing real-input smoke journey (actual Godot UI → bridge → Rust → HUD), capture Board A root and Board B Defense armed at 1280×720 and 1920×1080 using existing renderer-backed capture helper. Reuse the smoke results; no separate desktop replay, no extra acceptance states to capture. For the two board states, an opt-in capture run may resize the actual window to both resolutions at the same journey checkpoint and restore it, checking exact backing pixels. Maintain one logical layout. Verify parity with original boards, excluding yellow annotations and HPA-1350 changes; other states rely on automated assertions. No human/native-platform sign-off.
- All seven Godot smokes, the existing shutdown_quit_test full journey (manual invocation, not a new CI smoke), exported-build E2E with real binary (not skipped), and hosted CI pass. No Rust changes anticipated.
- One PR. Record actual MCP invocation, resolution, commit, commands/exit status, captures and parity notes in PR/CI artifacts; do not commit raw capture sets. Missing renderer/MCP or failing parity keeps draft.

## 6. Review decisions

Addressed design review at a5f3a8b: preserve existing BuildGrid paths and scene order; compact shared tile scene and price insets; reuse current Esc route; no Paused navigation guard; stage baseline and incremental smoke runs; include shutdown caller. Retain the ticket's two explicitly required resolutions, but only the two reference states and no duplicate desktop journey. The shared-container decision is a deliberate simpler implementation of the ticket's scene-authored submenus. Start overlay is not actually an input shield, so retain only the Start/Result navigation lifecycle check. Tile price fit and visual parity are pending runtime verification, not asserted to have passed.
