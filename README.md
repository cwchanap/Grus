# Grus

2.5D real-time strategy game built with Godot and Bevy ECS via godot-bevy.

## HPA-470 battlefield baseline

The first retained MVP slice runs a fixed-angle 3D Godot battlefield over a flat Bevy ECS simulation plane. Bevy owns stable unit identity, commands, occupancy/pathing, and authoritative movement. Godot owns presentation and input; gameplay transforms flow one way from Bevy into Godot.

The simulation runs on an explicitly configured **20 Hz Bevy fixed clock**. Godot presentation interpolates between the previous and current authoritative positions every visual update; the runtime smoke measured a maximum visual step of **0.095 world units** for a speed-12 unit, versus a 0.6-unit fixed-tick step without interpolation.

Occupancy changes use one shared `GridMap::set_blocked` seam. The map revision changes only when walkability actually changes, and active move orders replan once when they observe a newer revision instead of pathfinding every tick. This is the construction-facing occupancy contract consumed by later MVP work.

The first recorded desktop target is **Linux x86_64** with **Godot 4.7.2** and the repository-pinned **Rust 1.95.0** toolchain.

## HPA-471 economy skirmish

The runtime fixture has one human start: four Workers around one Research Center, 30 finite resource sources and starting stockpiles of 200 Food / 300 Scrap / 150 Coal / 0 Crystals. The authored `RESOURCES` table carries 30 contiguous ids in three tiers: six safe ring nodes at catalogue base (IDs 1–6), twelve inner expansion deposits at 2× base strictly inside the future 100×100 wall's interior (IDs 7–18), and twelve exterior nodes as four Food/Scrap/Coal clusters at 3× base outside its boundary (IDs 19–30). Node amounts are the catalogue bases — 1,000 Scrap, 1,500 Food, 1,500 Coal — scaled by tier, for authored totals of **27,000 Food / 29,000 Scrap / 28,500 Coal = 84,500** (the Phase-A eighteen ×1 nodes totalled 6,000 / 10,000 / 6,000 = 22,000). A worker whose source runs dry delivers its load and walks on to the nearest explored source of the same kind it can reach, and only idles when none is left. Aliens enter from the four fixture-authored map edges during the survival match; the exterior deposits are human expansion opportunities. Crystals are a stockpile/cost field earned by killing aliens — there are no crystal map nodes or gathering routes.

The resource budget is a sizing estimate, not measured match endurance: at the 2 units/s gather rate one continuously gathering worker can collect at most 2 × 2,700 s = **5,400 units in 45 minutes** before travel and deposit losses, so each kind's budget supports roughly five full-time gatherers for that span (27,000 / 5,400 = 5.0 Food, 29,000 / 5,400 ≈ 5.4 Scrap, 28,500 / 5,400 ≈ 5.3 Coal), plus the renewable underground rooms.

## HPA-1351 bigger survival map

The authored battlefield grew from 128×96 to **256×192 cells** — 49,152 fog states, quadruple the old 12,288 — on the unchanged 20 Hz flat simulation plane. `fixture.rs` owns `MAP_WIDTH`/`MAP_HEIGHT`; the Team-1 Research Center's 4×4 footprint anchors at (126,94) so its center (128,96) is the map midpoint, the four workers, Barracks/Depot anchors and safe ring sit at fixed `core_cell` offsets from it, and `ENTRY_ZONES` are the cardinal edge midpoints (128,0) / (255,96) / (128,191) / (0,96). `GrusBridge.map_layout_snapshot()` exposes the live width/height, core center and resource count; the ground `BoxMesh` (sized `(W, 0.2, H)` at `(W/2, −0.1, H/2)` with snow `uv1_scale` preserving one tile per eight world units), the camera map clamp, the minimap `ImageTexture`, and the fog-of-war and ruins consumers all take their dimensions from it instead of their own constants. Camera behavior is unchanged (−54° pitch, size 27 opening, wheel stops 18–117, size-54 benchmark framing); only the clamp bounds and a once-applied core-center offset follow the new dimensions.

The `RUINS` table was re-authored as thirteen sparse rectangles that keep the central construction/gather ring, the four cardinal access lanes, the benchmark staging regions and the future 100×100 wall perimeter (the boundary ring of the x 78–177 / y 46–145 square) clear; fixture tests exclude that perimeter for both ruins and deposits, and HPA-1352 owns the wall itself. Fog of war still tracks Unexplored/Explored/Visible per cell with the same 10-cell vision radius, and the minimap is a 256×192 one-pixel-per-cell `ImageTexture`. The resource census, budget arithmetic and worker-capacity estimate are in the HPA-471 section above; measured benchmark, survival-balance and smoke results are recorded in the Benchmark and Verification sections — every pre-HPA-1351 map measurement below is labelled historical.

## HPA-448 central-city relayout (historical layout before HPA-449)

HPA-448 moved Team 1's 4×4 Research Center to the map midpoint (footprint anchor (62,46), center (64,48)) and authored Barracks/Depot anchors around the safe ring. Its two-base fixture and passive Team 2 start were removed by HPA-449. Resource ids 13–18 remain the authored northwest/southeast expansion nodes.

The old central lane barriers are gone. The only static blockers are sparse authored **ruins**: one `RUINS: &[(GridPos, GridPos)]` inclusive-rectangle table in `fixture.rs`, applied through `GridMap::set_blocked_rect` and exposed read-only to Godot as `GrusBridge.obstacle_rects()`. `godot/scripts/ruins.gd` fits one imported ruin prop to each rectangle from that payload — ruin coordinates exist in exactly one place. The ruins stay clear of the human base, every authored source and worker cell, the central construction/gather ring, the N/E/S/W access lanes, and benchmark staging regions; fixture tests prove each exclusion.

The active catalogue builds on the HPA-448 winter roster: **Worker / Guard / Rifleman** units and **Research Center / Bunkhouse / Depot / Barracks / Wall / Gate / Gun Turret / Coal Furnace / Flame Tower / Crystal Lance** buildings. The Barracks is the single military producer (Guard and Rifleman); the Research Center is seeded-only and trains Workers. The Flame Tower and Crystal Lance are the HPA-188 research-gated advanced towers (25% and 50% unlocks — see below). The former Age/Age-up, Farm, Cavalry, Archery Range, and Stable systems were removed in HPA-448 checkpoint 1.

## HPA-290 winter terrain and ruined-city art

The ground — a `BoxMesh` sized to the live map layout, now 256×192 — uses a textured snow material. Static blockers cycle between snow-covered collapsed buildings, wrecked transports and frozen debris; Food, Scrap and Coal sources use distinct ration-cache, salvage-frame and coal-seam models. The [winter art pack](godot/assets/winter/README.md) includes all six GLBs, the snow texture, import settings, provenance and Blender regeneration source. The smoke checks actual imported geometry against bridge footprints and resource cells, checks the full visible resource silhouette against gathering picks at maximum zoom, and rejects physics bodies in static art. Simulation, occupancy, resource identities, fog and picking retain their existing contracts.

## HPA-291 frozen-city structure models

Every catalogue building renders painted pixel-art via HPA-697: `building_view.gd` preloads each kind's painted PNG from `godot/assets/structures/painted/` and the shared `construction_site.png`, and shows the site sprite until the bridge pushes `complete`, then swaps to the finished presentation exactly once — a depth-tested, unshaded `Sprite3D` pitched to the fixed −54° camera for eight kinds, the retained `wall.glb`/`gate.glb` models for Wall/Gate. Rust stays authoritative — `update_building_view_states` checks every Update and pushes `complete`/`cold` on first sight and transitions; the view caches early pushes until its `building_kind` meta lands, styles once, then stops processing while `set_state` keeps answering later pushes. Cold state tints painted sprites with the reversible icy `COLD_TINT` (warm restores `Color.WHITE`); Wall/Gate keep their plain 3D shading. Wall and Gate geometry meets neighboring tiles at the cell edges, so Wall–Gate–Wall runs read as one continuous line in either axis.

Building picking tests the projected silhouette of the active Model via ray-triangle intersection with closest-hit depth sorting along the camera ray (so foreground structures win over background ones and clicks on tall art or a wide footprint select their building at any zoom), alpha-tested against a shared per-texture opaque-pixel cache so painted sprites only pick on opaque artwork and transparent corners never do, falling back to the center radius only when no silhouette is hit (such as before art attaches or when clicking near small structures at wide zoom). The [structure pack](godot/assets/structures/README.md) documents the two retained seam GLBs (Wall/Gate), their triangle budgets, the shared grain texture and the Blender regeneration source. Smokes verify imported bounds stay inside the normalized cell with the base grounded on the floor plane, live views match their catalogue footprint scale and stay grounded, real Wall–Gate–Wall view runs share elevated seams in both axes, and real-input opaque-art clicks select the Research Center and Bunkhouse at maximum zoom. The economy journey checks construction-site→painted-sprite swaps and cold/warm tint transitions; the defense journey checks finished defense representations. Rendered 1280×720 frames of a completed painted city, construction in progress, cold deficit and recovery, and Wall–Gate–Wall runs in both axes — plus the full local gate results — are in [HPA-697's painted-sprite evidence record](docs/hpa-697-painted-sprite-evidence.md); the pre-paint GLB-era evidence remains in [HPA-291's record](docs/hpa-291-structure-art-evidence.md) as history.

## HPA-1198 painted unit sprites

All seven units (Worker, Guard, Rifleman, Swarmer, Spitter, Brute, Behemoth) render as painted sprites that match the painted buildings; the low-poly unit GLBs and their Blender pipeline are retired. `unit_view.gd` shows each kind's base pose from `godot/assets/units/painted/` as an unshaded, depth-tested `Sprite3D` with a baked contact shadow and no 3D shadow. The sprite stands upright and is stretched by 1/cos of the camera pitch, so under the orthographic camera it covers exactly the pixels a camera-facing sprite would, but its depth rises with height like a standing figure. A unit in front of a Wall, Gate, resource or construction site therefore covers it, and a unit behind one stays hidden (the wave smoke checks this with real camera rays on both sides of a completed Wall and Gate and behind a 1×1 site). A small slide toward the camera lifts the baked shadow off the ground without moving it on screen, and a tiny stable per-unit depth tie-break keeps overlapping units in a crowd from z-fighting. Worker swings stop while the session is frozen (Start, Paused, Result) and resume with it. Units are sized per kind by their painted figure (the `SIZES` table) and drawn larger than the old models, judged at 1920×1080 first: a Worker is about 38 px tall at default zoom there (25 px at 1280×720), a Behemoth about 76 px. The selection ring and health bar scale with the kind, and picking tests the sprite's opaque texels through the shared building alpha cache, including flipped sprites.

Motion is code only, with no new art frames: a left/right flip by heading, a walk bob and waddle, the action pose on every attack event (ranged tracers leave the action pose's muzzle) and on a swing cycle while a Worker gathers or builds, a short red flash on each health drop, and on death a corpse that topples over its feet and fades. Rust pushes the Worker work state (`set_working`, value-gated like the building view state) and stays authoritative; a killed unit's view is freed before the frame's event drain, so it hands its last presentation to `CombatFx`, which the kill's death effect topples. Art contract and import settings (mipmaps on): [unit art notes](godot/assets/units/README.md).

## HPA-1208 story intro

A short story plays when the player presses START, on every new game (the first START of a launch and every START after a restart), before the match begins: five panels, each crossfading over the one before. Panels 1 to 4 are AI-generated video clips made from the painted panels and the Start key art (`godot/assets/ui/frostline/intro/video/panel_1.ogv` to `panel_4.ogv`, Theora, 1280×720, 9 s, silent); panel 5 is a painted still (`godot/assets/ui/frostline/intro/panel_5.png`) drifting in a slow zoom and pan. All of it plays under two depth layers of falling snow and a low drifting fog, with a fading caption and progress diamonds, over the existing winter wind loop. Each panel has a Japanese voice line (`godot/assets/audio/voice/intro_ja/line_1.ogg` to `line_5.ogg`, one cinematic ElevenLabs narrator; the captions stay English until the game is localised). Panels 1 to 4 hold for 7, 6, 7.5 and 6.5 seconds so each line finishes before the next panel, or move on sooner on a click, `Space` or `Enter`, which cuts the line. The last panel waits, and its click begins the match; SKIP or `Esc` skips to the match at any time. The sim stays frozen in Start while the intro plays, so it costs no preparation time. Quitting (window close) during the intro closes it first, without starting the match, so its voice and clips stop before the audio shutdown drain starts. The **STORY** button under START replays the intro and lands back on Start without starting a match (it takes no keyboard focus, so `Space` on Start never replays it by accident). The Start key art itself keeps the same slow drift, snow and fog, so the title screen never sits still (`backdrop_drift.gd`, `weather.tscn`). It is a presentation overlay (`godot/scenes/story_intro.tscn`) above the Start screen, so the sim stays frozen in Start underneath. Only the launched game plays it on START: the smoke and benchmark scenes instance `main.tscn` under their own root, and any `BEVY_E2E` value skips it (START then begins the match at once), so tests stay deterministic. Captures: [HPA-1208 evidence](docs/hpa-1208-story-intro-evidence.md).

## HPA-449 alien survival

After Start, the match has a 300-second preparation countdown. The wave director announces fixture-authored entry zones during the final 30 seconds, launches the first wave at 300 simulated seconds, and continues every 100 seconds. Aliens use the existing spawn, AttackMove, movement and combat paths, with a 150-live-unit cap. Killing an alien with Team 1 credits its catalogue Crystal reward. Destroying the sole Research Center by aliens causes Defeat; HPA-188 (below) added the research Victory path on top of this director.

The wave HUD shows preparation/current wave, next arrival, incoming directions and live alien count. Brief minimap rings use the announced fixture anchors; individual alien markers and picking still require vision. Swarmer, Spitter, Brute and Behemoth use distinct primitive scales and role markers. See the [wave director contract](docs/superpowers/specs/2026-10-24-hpa-449-wave-director-design.md) and [verification evidence](docs/hpa-449-wave-director-evidence.md).

## HPA-450 defensive structures

The build panel offers Walls, Gates, and Gun Turrets (HPA-188 later added the research-gated Flame Tower and Crystal Lance to the same grid). Walls block both teams; a Gate is passable to human units from placement and blocks alien routes until it is destroyed. Wall and Gate placement stays armed for consecutive clicks. When barriers seal the Research Center, aliens use AttackMove to reach and attack a reachable structure under normal visibility rules. Completed Gun Turrets automatically fire at visible aliens in range and award Crystals through the shared combat path.

### Economy architecture

Bevy remains fully authoritative for gameplay. A typed catalogue (`crates/grus-sim/src/catalog.rs`) is the single source of costs, build/train seconds, footprints, unlocks, population values, speeds, and gather rates. The core economy modules are:

- **commands** — player command application, ownership validation, `RejectReason` codes, unit spawning
- **economy** — worker tasks, gather/carry/deposit, resource sources, drop-off routing
- **buildings** — placement validation, automatic staffing, construction, completion grants (Dropoff, production queues, turret combat)
- **production** — FIFO queues, combined surface/Shelter population caps, spawn clearance, rally points
- **underground** — one paid dig, four room slots per completed level, independent construction timers and fractional room income
- **heat / research** — live surface efficiency plus geothermal supply, and heat-scaled surface research plus cold-independent Labs

Systems tick in a fixed order (waves → underground → heat → combat → movement → economy → construction → production → research → visibility) so completions land deterministically. Godot drives gameplay only through `GrusBridge` command calls (move/stop/gather/place/resume/enqueue/rally/excavate/build_room) and reads state through typed snapshots: `economy_snapshot` (stockpiles, population, idle workers, heat supply/demand/surface efficiency, last reject code), `building_snapshot` (completion, construction/queue progress, live builder count and working builder count, the Rust-computed remaining construction seconds, blocked reason, rally), the read-only `placement_preview`, static `catalogue_snapshot` (builder cap alongside the underground room costs/effects/minimum levels), and dynamic `underground_snapshot` (depth, Rust-priced next dig, progress and indexed slots). Numeric reject/blocked codes follow `RejectReason` declaration order; presentation flows one way from Bevy into Godot views.

## HPA-472 combat and match lifecycle

Combat runs in `grus-sim` on the same fixed tick: melee/ranged range and cooldowns, attack-move acquisition with pursuit, and building attacks that path to the nearest walkable perimeter and range-check against `Footprint::closest_point`. Godot stays presentational: contextual right-click attacks on enemy units/buildings, `Q`-armed attack-move, health bars and role markers on unit/building views, and transient tracer/hit/death effects with a generated audio blip — all driven by Playing-gated `CombatEvents` drained from the bridge.

The match lifecycle is simulated-side: the skirmish boots into **Start** (gameplay orders reject with `SessionLocked`), the Start button moves to **Playing**, and `Esc` or the Pause button toggles **Paused** (sim and cosmetics freeze; interpolation collapses `previous = current` so nothing oscillates). In HPA-449, aliens destroying the sole Research Center settles **Result/Defeat**; since HPA-188, reaching the 24,000-point research target settles **Result/Victory** for Team 1 through the same session path. Later gameplay mutation is rejected. Restart/Quit belong to Result: Restart reseeds one fresh match — no duplicate nodes, stale ids, leftover selection/control groups, or lingering effects; Quit exits the app. Workers, buildings, and construction sites die with full economy/occupancy/queue cleanup.

Fog of war is owned by HPA-473 (next section). HPA-445 removed the economic AI and HPA-449 removed the passive Team-2 base; the wave director now spawns actual alien attackers. Fog still controls which live aliens and markers are visible.

## HPA-473 fog of war and minimap

### Fog of war

Visibility is simulation-owned: `VisibilityMap` in `grus-sim` tracks three states per cell — **Unexplored**, **Explored** (remembered terrain, no live units), and **Visible**. Every unit projects a circular vision radius of **10 cells (Euclidean)** each tick, and completed buildings reveal from the boundary cells of their footprint (identical union to every cell — an interior cell's circle is always subsumed by the edge cells'). Standalone resource sources stay visible on the map once explored; enemy units and buildings require **current** vision to be shown, targeted, placed against, or gathered near. The boundary is enforced in the sim (combat acquisition, building placement, gather routing reject hidden targets — and unknown ids answer like missing ids so reject codes cannot probe fog) and again in the views: rendering, click picking, building inspection, combat tracers, and the minimap all hide what Team 1 cannot currently see — no hidden-enemy leak through any presentation path.

### Minimap

The minimap is a **256x192 runtime `ImageTexture`** (1 px per cell, dimensions from `map_layout_snapshot()`) redrawn from the Team-1 fog states: friendly markers always, enemy markers only while currently visible, resource markers once explored, plus the camera viewport rectangle. Left-clicking the minimap **recenters the camera only** — it never issues gameplay commands and never reveals anything.

### Runtime setup

The runtime match is a **human Team 1 survival battle against alien waves**. It starts with one Research Center, four Workers, and the authored resource stockpile; aliens attack after the 300-second preparation period. Fog of war, the minimap, combat, Defeat, restart and the session-free benchmark remain operational. Restart returns the match to a fresh **Start** state: initial fog (explored cells back to Unexplored, aliens hidden again).

## HPA-181 heat and cold: surface efficiency

Completed Team-1 buildings demand heat; the Research Center supplies **+15** while alive and completed Coal Furnaces add **+12 each** while their fuel lasts. The icon-first top bar reports the live flow as heat supply / demand plus `surface <p>%`, with a supply-versus-demand bar and cold chip appearing only below full efficiency, straight from `economy_snapshot`'s `heat_supply`/`heat_demand`/`surface_efficiency` — a real deficit is never rounded up to 100%. Completed heat-consuming painted sprites take the shared reversible icy `COLD_TINT` modulate while efficiency is below 100% and return to warm white when warmed; buildings that demand no heat (Walls, Gates, furnaces) are never tinted, and no overlay material exists.

| Completed structure | Heat supply | Heat demand |
| --- | ---: | ---: |
| Research Center | +15 | 10 |
| Bunkhouse | 0 | 1 |
| Depot | 0 | 1 |
| Barracks | 0 | 3 |
| Gun Turret | 0 | 2 |
| Flame Tower | 0 | 3 |
| Crystal Lance | 0 | 4 |
| Wall / Gate | 0 | 0 |
| Coal Furnace | +12 when fueled | 0 |
| Any construction site | 0 | 0 |

`efficiency = demand == 0 ? 1.0 : clamp(supply / demand, 0.25, 1.0)` — a deficit floors at **25%**. Cold slows only the surface work completed buildings perform: Research Center/Barracks training, completed combat-tower firing (Gun Turret, Flame Tower, Crystal Lance) and the surface portion of passive research all scale with efficiency; underground Labs remain additive and cold-independent. **Cold does not slow** worker gathering/carrying, construction speed, unit movement, or unit combat — units have no surface efficiency. A completed Coal Furnace (2×2, 80 Scrap, 20 s, Team 1 only) burns **0.5 Coal per simulated second** from the team stockpile while Playing; when Coal runs out its output and burn stop on the next tick until gathering refuels. Heat is a live flow, not a stockpile — there is no heat currency or storage.

## HPA-188 research, advanced towers and Victory

The survival match is winnable: while **Playing**, Team 1 banks monotonic **research points** toward a **24,000-point** target. Passive research accrues at **2 points per simulated second × surface efficiency + 1 point/s per completed Lab**, so a cold base slows only the surface term (like training and turret cooldowns), never the underground Lab contribution. The top-centre research card shows points, floor-percent and a live **ETA = remaining ÷ live rate** — an estimate that follows the heat-scaled rate, never a fixed countdown. Research freezes in Start/Paused/Result and resets to zero on restart.

The **Analyze** button in that card is enabled while Playing whenever the owned, completed Research Center exists — no selection is needed. Each press queues an immediate conversion of **10 Crystals into +90 points** through the ordinary command/feedback path — never a production queue. Affordability is not pre-checked in the UI, so an unaffordable press surfaces `Command rejected (InsufficientResources)` (reject code 8) with the stockpile and points untouched.

Milestones derive from the monotonic total — no stored unlock flags:

| Research | Effect |
| --- | --- |
| 25% (6,000) | **Flame Tower** buildable (2×2, 120 Scrap + 60 Coal, 25 s, range 3, +10 vs Swarmer, heat demand 3) |
| 50% (12,000) | **Crystal Lance** buildable (2×2, 150 Scrap + 40 Crystals, 30 s, range 10, +15 vs Brute, heat demand 4) |
| 75% (18,000) | Every *subsequently launched* wave gets a 1.5× threat budget; already-committed rosters are unchanged |
| 100% (24,000) | Team-1 **Victory** through the existing MatchSession Result overlay |

Locked build buttons render their catalogue-derived `Unlocks at N research` threshold and disable while the live total is below it; sim placement validation stays authoritative either way. Victory and the alien-destruction Defeat share one rule: the first settled Result wins — a lethal hit on the Research Center in the same tick as the target's reach still defeats.

The Godot boundary is covered inside the existing smokes: the bridge smoke pins the research HUD geometry, the exact `research_snapshot` surface (numeric finite `points`/`rate_per_second`/`eta_seconds`), catalogue-bound tower locks/tooltips and a real-input Analyze leg; the combat lifecycle smoke exercises the fresh **zero-Crystal** Analyze press through real viewport input (typed reject 8, no spend, no +90 jump), live bar/ETA progress at 20×, and the real `_restart_match` path returning research to zero. Full 24,000-point Victory, exact milestone thresholds and the 75% wave escalation are pure-Rust `grus-sim` contracts — a natural run is ~38–45 simulated minutes, far beyond a 45–90 s CI smoke.

## HPA-288 underground levels and rooms

**Tab** toggles the scrollable underground panel, including after a button has keyboard focus. **Esc closes an open panel without pausing**; with it closed, Esc retains placement-cancel/pause/resume behavior. The Research Center need not be selected. Click **Excavate** to pay once up front; only one dig runs at a time. Each completed level provides four slots. Arm a room kind, then click an eligible empty slot to pay for automatic construction. Without an armed kind, empty slots are disabled; arming Lab disables L1/L2 targets with `Requires L3`, while switching to Shelter makes L1 eligible again. Occupied/building slots cannot be clicked again. Kind tooltips show costs, time and effects from the Rust catalogue. Prices below are provisional; HPA-289 owns final tuning.

| Room | Minimum level | Scrap | Build time | Completed effect |
| --- | ---: | ---: | ---: | --- |
| Shelter | 1 | 50 | 15 s | +10 shared population capacity (combined cap 100) |
| Greenhouse | 1 | 75 | 20 s | +0.5 Food/s |
| Coal Vein | 2 | 90 | 25 s | +0.4 Coal/s |
| Geothermal Tap | 3 | 120 | 30 s | +15 heat at L3, +5 for each deeper level; no Coal burn |
| Lab | 3 | 150 | 30 s | +1 research point/s, outside the surface cold multiplier |
| Deep Mine | 4 | 150 | 35 s | +0.4 Scrap/s |

Minimum levels are not exclusive: any unlocked kind can be repeated in separate slots on that level or deeper, including L5+. There is no arbitrary depth cap. To excavate level `n >= 1`: Scrap is `round-half-up(100 × 1.6^(n−1))`, Coal is half the **rounded Scrap**, rounded up, and duration is `30 + 15 × (n−1)` simulated seconds. At very deep levels, Scrap and duration saturate at `u32::MAX` rather than wrapping; Coal is ceiling-half of the saturated Scrap. Godot displays Rust's computed values.

| Target level | Scrap | Coal | Dig time |
| --- | ---: | ---: | ---: |
| L1 | 100 | 50 | 30 s |
| L2 | 160 | 80 | 45 s |
| L3 | 256 | 128 | 60 s |
| L4 | 410 | 205 | 75 s |
| L5 | 655 | 328 | 90 s |

Rooms require **no workers, pathing, fuel or underground heat demand**, and neither digging, construction nor room output is slowed by surface cold. Construction of independent rooms can overlap each other and a deeper dig. Resource rooms bank fractional income into the ordinary stockpile only after completion (not retroactively on their completion tick); completed Shelter/Tap/Lab benefits are available to later systems in that same tick. Research now accrues at `2 × surface_efficiency + completed Labs` per second and still uses the single existing ETA/Victory path. Start, Pause and Result freeze underground timers/output; the panel remains inspectable with purchases disabled. The living Research Center is required. Purchases are non-cancelable; Restart clears all depth, rooms, paid jobs and fractional remainders.

The ordinary four-worker Rust feasibility test gathers real resources for L1–L3 plus Tap+Lab (786 Scrap / 258 Coal total), completing at **179.65 simulated seconds**, **120.35 s before wave 1**. The standalone Godot smoke uses real selection/Gather and paid Buttons, then additionally funds two surface Barracks to prove Lab +1/s under actual cold (15/16 heat → 2.875 research/s) before a Tap supplies +15 heat (30/16 → 3 research/s). It also checks focused Tab/Esc, pause freeze, 1-based levels/0-based slots, disabled-click no-queue/no-spend and mouse shielding, HUD queue/rejection feedback, and the production controller Restart handler. No stockpile injection or timer skips are used. The measured local headless run (Godot 4.7.1, macOS arm64, debug non-e2e extension) took **14.59 s**, observed at least **740 Scrap / 110 Coal** in worker deposits, and finished with **35–40 simulated seconds** of preparation remaining across measured local runs. It retasks the Coal worker to Scrap once L3 Coal is funded. Linux CI gates both exit 0 and `GRUS_UNDERGROUND_SMOKE_OK` within 45 seconds; this local run is not hosted-CI or Linux-export evidence.

### Build and launch

Install Godot 4.7.2 Standard with matching export templates, then from the repository root:

```bash
cargo build -p grus-godot
mkdir -p godot/bin
# Linux/CI loads the .so, macOS loads the dylib — copy the one for your platform:
cp target/debug/libgrus_godot.so godot/bin/libgrus_godot.so
cp target/debug/libgrus_godot.dylib godot/bin/libgrus_godot.dylib  # macOS
codesign --force --sign - godot/bin/libgrus_godot.dylib            # macOS: copying can invalidate the ad-hoc signature
godot --headless --path godot --import                             # import assets (fast when cached)
godot --path godot
```

`just run` does all of the above.

The `--import` step also registers the GDExtension on a clean clone (it writes `godot/.godot/extension_list.cfg`); run it every time, since a registered extension does not mean the assets were imported. The library in `godot/bin/` must be re-copied after every rebuild — a stale binary fails at startup (for example a false duplicate-`UnitId` panic) rather than silently.

### Verification

```bash
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --locked -- -D warnings
cargo test --workspace --locked

godot --headless --path godot --editor --quit-after 120
godot --headless --path godot res://scenes/smoke_test.tscn
godot --headless --path godot res://scenes/reset_test.tscn
godot --headless --path godot res://scenes/economy_smoke_test.tscn
godot --headless --path godot res://scenes/combat_lifecycle_smoke_test.tscn
godot --headless --path godot res://scenes/wave_smoke_test.tscn
godot --headless --path godot res://scenes/defenses_smoke_test.tscn
godot --headless --path godot res://scenes/underground_smoke_test.tscn
```

The main Godot smoke first drives the story intro from the Start screen through real input (STORY opens it, click and Space walk all five panels, and the last click, `Esc` and SKIP each land on Start without leaking keys or clicks). It then presses START with the intro handover on: the intro opens with the sim frozen in Start, and SKIP begins the match while the wind loop keeps playing. It exercises real input-derived click/box/additive selection, control groups, move, `E` stop, `Q`-armed attack-move dispatched on the right button's release at the press point, HUD input shielding, zoom, pan, the 20 Hz cadence and interpolated presentation. It pins battlefield contracts: the boot camera frames the live Research Center, rendered `Ruins` match `GrusBridge.obstacle_rects()`, blocked-ground clicks receive `unreachable` feedback, and a human scout reveals an expansion resource before leaving it explored under fog. Its research section pins the panel geometry, the exact numeric `research_snapshot` surface, the City/Defense build submenus' catalogue-bound tower locks and the selection-independent Analyze dispatch through real input. Every pre-wave Playing smoke checks the shared wave snapshot before exit or reset. On the 256×192 layout the main smoke additionally pins all six safe sources' on-screen projections at the legacy wide framing, WASD pan clamping at the new map edges, normalized minimap center/corner clicks verified against independently recomputed fog pixels and marker positions, and a near-west-edge camera pre-position for the opt-in edge capture; its Playing-phase window proves camera-only minimap clicks issue no orders and do not bump the visibility revision, and its stop/restore window re-issues each parked contributor's recorded task — records with neither a recorded source nor a recorded goal — pure `Idle` with nothing parked — get a state-only check, and every issued restore's acceptance verdict plus the restored task state is certified. The reset smoke requires exactly 4 unit views / 1 building view / 30 resource views, unique stable ids and the starting 200/300/150/0 stockpile.

The economy smoke retains its full real-UI gather/build/train/rally/reject loop at 20×, split into guarded preparation legs. Its second leg proves the HPA-181 heat boundary with real input: warm 15/13 baseline after the Barracks, a Depot+Gun Turret deficit (15/16 → `surface 94%` and the icy sprite tint), a completed Bunkhouse deepening it (15/17 → `surface 88%`), a zero-demand Wall and Gate standing through the same deficit (still 15/17, never tinted), a fueled Coal Furnace restoring 27/17 with tint recovery, visibly decreasing Coal, and funding through real gather cycles. A dedicated construction leg runs at 1× headless (0.5× in a windowed run so a slow renderer's click machinery still fits inside the build window) through real input: no-selection placement with a red blocked ghost and a right-click cancel, one paid Bunkhouse, four gathering workers auto-dispatched to four distinct perimeter slots, the exact `Builders n / 4 · k× speed · …` readout in its waiting (second site), en-route (completion handoff), working, frozen-em-dash (Paused) and completed states with the shaped text inside the pinned 384×34 label and no row overlap, batch right-click without eviction, the quarter build time from the four-working snapshot, the handoff to the waiting site, the return to the original Food/Coal sources with the carried load banked, and a restart that clears the sites and selection.

The combat lifecycle smoke arms attack-move with `Q` and dispatches it on the right button's release at the press point against a staged ground target, then attacks the revealed alien with a later plain contextual right-click; it checks fog-gated markers and a Crystal kill reward, freezes combat while Paused, resumes into an alien-caused Defeat, and checks Result input lock and restart freshness. It also drives the HPA-188 research boundary in its fresh zero-Crystal window — the enabled Analyze button pressed through real input returns typed `InsufficientResources` (code 8) with nothing spent or banked — plus live bar/ETA progress at 20× and the restart path resetting research to zero. On the fresh Start screen, the smoke presses START with the intro handover on and verifies the intro opens again with the sim frozen and SKIP begins the match. The dedicated wave smoke adds Start/Pause countdown freeze, HUD warning text, authoritative minimap-anchor pings and their expiry, plus labeled white-box checks of all four role silhouettes, and runs the same shared journey including the research leg. The HPA-450 defense smoke builds a wall ring from the live Research Center footprint through the UI, proves human Gate traversal, observes a fogged alien Gate breach and post-breach structure damage, and verifies a Gun Turret Crystal kill and building-origin tracer.

### Controls

The Start overlay shows a compact first-run controls label until the match starts:

```text
Select: left click / drag / Shift
Command: right click (on release)
Attack-move: Q then right click
Stop: E
Pause: Esc when no menu/targeting is open · Underground: Tab
Camera: WASD / arrows · wheel · right or middle drag · edge
Minimap: click to recenter
```

The full reference:

- Left click: select a friendly unit or building — a unit keeps the click unless a real opaque building silhouette in front of the unit's visible geometry wins it (the unit's mesh depth when the ray meets its body, otherwise its ground-level body reference); a fallback-only building hit never steals a unit
- Shift + left click: add to selection
- Left drag: box select
- Right click: the press only begins a gesture — nothing is issued until the release. A drag whose displacement from the press point reaches 6 px latches a camera pan and issues nothing (armed placement and armed orders stay armed); a short release — one whose drag never latched and whose pointer ends less than 6 px from the press point — issues exactly one contextual command at the press point: it cancels armed placement, fires an armed order (move, attack-move, gather or rally targeting) at that point, or otherwise gathers on a resource, resumes construction on an incomplete friendly building, attacks an enemy unit/building only while the selection holds a combatant (an enemy body pixel behind an opaque building of either team is not targetable, so that click stays a move; and when the click names a gather/resume target only a direct silhouette hit on the enemy preempts it — a 20 px fallback pick cannot), set a rally point when a producer is selected, otherwise move
- `Q`: arm attack-move; the next right-click moves to the ground point and engages enemies acquired on the way
- `E`: stop selected units
- `Tab`: toggle the underground panel (also when a panel button holds focus)
- `Esc`: close an open underground panel without pausing; otherwise cancel armed placement, clear an armed order, close an open build submenu, or pause/resume — one layer per press
- `Ctrl+1` through `Ctrl+9`: assign a control group
- `1` through `9`: recall a control group
- Mouse wheel: zoom in 9-unit steps between camera sizes 18 and 117; the match opens at size 27 — twice as close as before — with the former 54 view three wheel-out steps away
- Middle drag or right drag: pan the camera; right drag keeps the viewport center on the map
- Arrow keys or WASD, or resting the mouse on a window edge: pan the camera; the view stays on the map. WASD, `Q` and `E` use physical key positions and the on-screen hints use the active layout's keycap labels, so camera panning and order shortcuts do not overlap on non-QWERTY layouts
- Minimap (bottom left): left-click recenters the camera on that map cell (view only — no commands, no reveal)
- Wheel zoom and middle-drag pan intentionally keep their legacy behavior in every session phase, including behind the Start/Result overlays; WASD/edge pan and right-drag gestures are phase-gated
- Build buttons (bottom panel): the root row shows City and Defense; either opens that submenu (no command, no selection change) with Back first. City holds Bunkhouse/Depot/Barracks/Coal Furnace, Defense holds Wall/Gate/Gun Turret plus the research-gated Flame Tower (25%) and Crystal Lance (50%). Back cancels an active placement and returns to the root row. Placement stays a separate targeting mode: Wall and Gate stay armed for consecutive left-clicks. Locked towers show their unlock threshold in the tooltip and enable when banked research reaches it. Placement needs no worker selection — no selection, a soldier or a building selection all place the same way without changing it: a valid footprint is paid once and staffed automatically by up to four idle or gathering workers, and a site with no reachable worker waits without progress. A footprint with no possible approach cell rejects. The ground preview renders green when valid and red when blocked; right-click or `Esc` cancels placement without issuing a world command and without closing the submenu. Selecting an incomplete friendly site keeps its health and construction percent and replaces the rally row with the live builder readout — `Builders n / 4 · k× speed · t s left`, `0× speed · Waiting for workers` with none assigned, `0× speed · Workers en route` while they walk, and the em dash instead of a countdown while Paused; a completed site restores its normal rally/queue panel and enemy sites never show a builder line.
- Train buttons: on the root row (hidden while a build submenu is open), queue Worker on a selected Research Center, or Guard/Rifleman on a selected Barracks
- Analyze button (top-centre research card): enabled while Playing whenever the owned Research Center is alive — no selection required — converts 10 Crystals into +90 research points; the sim's typed reject shows in the status line when Crystals are short
- Idle button (top right): selects and navigates to the next idle worker
- Underground button (above the minimap): the same toggle as `Tab`
- START (Start screen): plays the story intro, then begins the match; inside the intro, click, `Space` or `Enter` shows the next panel and SKIP or `Esc` skips to the match
- STORY button (Start screen): replay the story intro and return to Start

HUD controls consume their mouse events so UI interaction does not leak into world commands.

### Reset modes

- **Fixture reset** (`reset_fixture`, used by `reset_test.tscn` and the Result **Restart** button): despawns gameplay and reseeds the 4-worker / 1-Research-Center / 30-resource survival fixture with starting stockpiles, a fresh wave clock, zeroed research and empty underground depth/jobs/rooms.
- **Benchmark reset** (`reset_benchmark_fixture`, used by `benchmark_200.tscn`): reseeds a **session-free** 200-unit stress workload — the Research Center inside an authored fortress of **146 completed buildings** (92 Walls, 4 Gates, 24 Gun Turrets, 10 Flame Towers, 6 Crystal Lances and 9 Coal Furnaces, with a benchmark-only 400 Coal stockpile) defended by 50 humans: 4 Workers gathering the safe sources plus 23 Guards and 23 Riflemen holding the four gate lanes on accepted `AttackMove`s. The **150 actual Team-2 aliens** are spawned through the shared wave/`AttackMove` path at the synthetic `BENCHMARK_WAVE = 100` — a live-cap stress load only, whose overflow HP is not representative of normal wave-20-to-25 balance. It keeps the authored resource set and fog of war. A missing `MatchSession` reads as Playing, so the benchmark remains active without a lifecycle overlay. It is never used by the runtime match or other smokes.

### Linux x86_64 export

```bash
mkdir -p build
godot --headless --path godot --export-debug "Linux x86_64" ../build/Grus.x86_64
./build/Grus.x86_64
```

For a reproducible release package on a Linux x86_64 host (Godot and the Linux export templates already installed), run:

```bash
./scripts/package_linux_x86_64.sh
```

The script builds `grus-godot` in release mode, stages the extension into `godot/bin/`, exports the `Linux x86_64` preset into `dist/grus-linux-x86_64/`, and archives the full directory as `dist/grus-linux-x86_64.tar.gz`. The script installs nothing and downloads no toolchains.

`GRUS_MAIN_SCENE` (optional) temporarily swaps the packaged main scene and `godot/project.godot` is always restored afterwards, on success, error or interruption. It exists for the hardware-acceptance benchmark package only — a release package built with it would boot the benchmark instead of the game:

```bash
GRUS_MAIN_SCENE=res://scenes/benchmark_200.tscn ./scripts/package_linux_x86_64.sh
```

CI also boots the exported executable headlessly and verifies that the Rust GDExtension initializes successfully.

## Testing / CI

CI runs four jobs. `rust-build-lint` gates formatting, Clippy, and workspace compilation. `unit-tests` enforces the 90% `grus-sim` line-coverage gate and runs the `grus-godot` library unit tests. `survival-balance` runs the ignored release survival-balance guard in its own job because the full release build is too heavy for `unit-tests`. `e2e` runs the Godot import, the bridge/reset/economy/combat-lifecycle/wave/defense/underground smokes, the Linux export validation, the bevy-e2e boot test against the exported build, and the 200-unit benchmark.

Rust build/lint:

```bash
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo build --workspace --locked
```

Unit coverage:

```bash
cargo llvm-cov -p grus-sim --all-targets --fail-under-lines 90 --locked --ignore-filename-regex 'tests\.rs$'
cargo test -p grus-godot --lib --locked
cargo test -p grus-godot --lib --features e2e --locked -- --test-threads=1
```

E2E:

```bash
cargo build -p grus-godot --features e2e --locked
# stage extension and export Godot build as CI does
GRUS_E2E_BINARY=<path-to-exported-grus> \
  xvfb-run -a cargo test \
  -p grus-godot \
  --features e2e \
  --test e2e_boot \
  --locked \
  -- --test-threads=1
```

`GRUS_E2E_BINARY` must point at the exported Grus executable (stage the extension, then `godot --headless --path godot --export-debug "Linux x86_64"` as in the export section above); without it the e2e test skips loudly instead of running.

## Benchmark

The benchmark fixture (50 human defenders and 150 aliens, see **Reset modes** above) exists only for `benchmark_200.tscn` after an explicit benchmark reset; the scene pins the inherited camera to the legacy wide 54 framing so the numbers below stay comparable across the closer player default. The runtime match and other smokes run the one-base fixture. Since HPA-289 the workload is the walled-city stress fixture described there — a 146-building fortress under a synthetic wave-100 horde — so every earlier measurement below (the pre-fortress 50/150 runs, the older mixed 100-vs-100 scenario and the historic one-core timings) is **not comparable**. On the 256×192 map the fortress, rally points and staging offsets are unchanged `core_cell`-relative positions around the recentered city. The scene samples for a real-time duration set by `GRUS_BENCHMARK_SECONDS` (default 10, must be positive and finite): it waits for 200 live unit views with the exact team census plus all 146 building views with the sole Research Center identity, and for the fog revision to advance, then records frame times plus live-unit and visible-in-tree unit counts (the visibility-flag render-load proxy), failing a sample that shows neither movement nor combat while the battle is still contested. Note `GRUS_BENCHMARK_SECONDS` bounds **wall-clock** time, not simulated time — on a slow renderer the fixed 20 Hz ticks lose time and a single long frame overshoots the sample deadline, so wall-clock seconds do not translate one-to-one into simulated seconds.

During measurement the runner issues no scripted orders: the wave director itself retargets aliens — Research Center first, then the lowest-id team-1 building, then the lowest-id live team-1 unit — so the session-free workload keeps alien intent through the ordinary command paths after the core falls. Workers retain their gather tasks; units are never respawned or healed, and attack cooldowns are unchanged. The liveness gate requires movement or combat in each window only while the battle is contested (each side still has live units or live buildings); after one side is fully extinct, quiet windows are the real end state and pass. The earlier scripted `replay_benchmark_orders` seam was removed — its per-5-second route-planning bursts had been distorting the measured max/p99 frame times.

- **HPA-1351 local software-GL samples (256×192 map):** all on this aarch64 host (4× Neoverse-N1) under `LIBGL_ALWAYS_SOFTWARE=1` + `xvfb-run` at 1920×1080 with `--rendering-method gl_compatibility` — real llvmpipe (`adapter=llvmpipe (LLVM 22.1.3, 128 bits)`, `vendor=Mesa`) — scene-pinned camera size 54, `GRUS_BENCHMARK_SECONDS=10`, debug non-e2e `libgrus_godot.so`, exit 0 with the full `GRUS_BENCHMARK_200` sentinel. Four runs were recorded across revisions; none is an uncontended final-head measurement. **Pre-routing-fix revision** (before the `plan_move_route` bounded flood — a route-planning change shared by the wave-100 launch, gameplay AttackMove and rally dispatch, not reset-only; the path-call profile covered an early window of the seeded workload's ticks and showed 0–2 calls per 20 ticks on both sides of it, so no frame-cost delta is expected over that window — host load is a possible contributor to the observed spread), Godot 4.7.2 Standard (`ed1daf0bf`), host load ~10–20: `duration_s=10.69`, 6 frames, mean 1782.460 ms (p50 1836.511, p95/p99/max 2077.141; 0.6 fps); live units 200 / 200.0 / 200, visible-in-tree 50 / 50.0 / 50, `visibility_revision=70`; all 146 buildings stood at sample end (CoalFurnace:9, CrystalLance:6, FlameTower:10, Gate:4, GunTurret:24, ResearchCenter:1, Wall:92); heat 123 supply / 112 demand / 1.000 efficiency; coal 382. **Instrumented combat-event runs** (temporary `combat_event_total` prints in `benchmark_200.gd`, since reverted — the committed script prints no event counts): a **Mono** `v4.7.2.stable.mono.official.ed1daf0bf` run (`duration_s=10.72`, 5 frames, mean 2144.262 ms) and a **Standard** `ed1daf0bf` run (`duration_s=11.72`, 5 frames, mean 2343.638 ms) whose staged extension predated the final bounded-flood algorithm — both on pre-final revisions, superseded, but both recorded `combat_event_total()==0` across warmup plus the entire sample. **Final bounded-flood revision** (`.so` built from `93d8774`, committed script), Standard `ed1daf0bf`: `duration_s=10.06`, 4 frames, mean 2514.307 ms (p50 2688.594, p95/p99/max 2868.035; 0.4 fps); live 200/200/200, visible-in-tree 50/50/50, `visibility_revision=55`, the same 146-building census and heat, coal 386 — taken while sharing the host with the 60-sim-second `benchmark_workload` fixture test (load ~13–26), an artificial worst case CI's sequential steps never see, so uncontended final-head timing is unmeasured. Same-host BEFORE/AFTER against the last 128×96 measurement (task-1 §5b — same Standard binary, flags, llvmpipe renderer and 1920×1080 resolution): mean frame 816.919 → 1782.460 ms on the quieter pre-fix run and 2514.307 ms on the contended final-head run (~2.2–3.1×, host load a possible contributor — the runs differ in revision and contention and do not isolate its effect), frames 13 → 6/4, live units 198 → 200, visible-in-tree 117 → 50, visibility revision 131 → 70/55, building census and heat identical, coal 368 → 382/386. **Observed contact difference:** every new-map sample recorded zero deaths and only the 50 defenders visible; the instrumented runs give the transit reading direct `combat_event_total()==0` evidence — the wall-clock window is best read as alien *transit* on the longer routes (~11 s for a speed-8 Swarmer's north straight line, ~38 s for the speed-3 slowest on W/E, per the spec arithmetic, excluding detours/congestion) — while the old-map run's "combat" reading (2 dead units, 117 visible) is inference from deaths/visibility because it predates the event counter; the two sides are not like-for-like evidence classes, and the event evidence comes from non-final instrumented runs. Real combat is proven by the unchanged Rust gate instead (next bullet). Frame-cost read: the ~2.2–3.1× mean-frame increase is consistent with the geometric growth — 4× fog cells (49,152 vs 12,288), a 4×-area minimap bitmap, longer alien routes — but no single bottleneck was measured hot, the early-tick profile showed 0–2 path calls per 20 ticks, CI enforces no FPS floor (contract is exit 0 + sentinel), so nothing was optimized and the packed-RGB `Image.set_data` minimap candidate stays unused. Local software-GL evidence only — not hosted CI and not the (still blocked) Linux hardware reference host.
- **HPA-1351 Rust-side gates (256×192, unchanged tests):** `benchmark_workload_keeps_real_activity_for_the_sixty_second_sample` passed unmodified — `1 passed` in 1409.39 s debug — with per-second movement-or-combat liveness while contested, a tower shot during simulated second 60, `surface_efficiency == 1.0` at both ends, a perimeter breach with map-revision advance and cleared walkable cells, and `live_aliens >= 100` at t=60 all holding on the bigger map (the longer transit the spec arithmetic predicted did not break the window). The benchmark census/staging tests passed alongside (2 passed in 602.60 s). The ignored release `survival_balance` guard passed unchanged: `fixed_defense_survives_wave_10_and_falls_before_wave_40` kept the checkpoint (survived the wave-10 deadline boundary Playing, core alive, both turrets having fired) and settled Defeat `MatchResult(TeamId(2))` during **wave 12** at **1420.60 simulated s** on an identical wave clock (154.26 s wall) — longer alien transit produced neither stalemate nor premature end, so no balance retuning was made or needed.
- **HPA-1351 benchmark-reset cost and CI timeout (256×192):** `reset_benchmark_fixture` runs `seed_match_world` + `extend_with_benchmark_workload` synchronously, and the workload's tail launches synthetic wave 100 — one `dispatch_attack_move` per alien, 150 route dispatches whose slot probes run A* over the 4× cell count. The fortress wall ring puts the research core outside alien reach, so every launch probe exhausted its reachable component; measured pre-fix `benchmark_reset` was ≈ 413–502 s on this host versus ≈ 53 s on 128×96. `plan_move_route` now answers the remaining slot candidates with one bounded reachability flood instead of one A* each — an earlier prototype of that change measured 38.7M → 24.5M expanded search nodes (−37%; the final bounded variant was not independently re-counted) and the measured workload wall dropped 288.29 → 188.97 s in a controlled same-host A/B. Reset-stage wall time on this 4-core aarch64 host, by revision: ~413–502 s pre-fix; the superseded full-flood revision ~155 s (concurrent with a cargo build/test), ~267 s (quieter) and ~670 s (load ~25); the final bounded-flood revision has a single local measurement, ~426 s reset (~454 s whole step) taken while sharing the host with the 60-sim-second fixture test — an artificial worst case CI's sequential steps never see — so uncontended final-revision timing is unmeasured locally. Because the work is bounded and one-time (0–2 path calls per 20 in-game ticks in the profiled window), the CI benchmark step's `timeout` was raised 90 s → 600 s (~1.3× headroom over the only final-revision measurement, still failing a true hang); hosted-runner timing cannot be measured without pushing and x86 CI speed is unverified, so the bound must be re-checked on the representative runner — the `GRUS_BENCHMARK_SECONDS=10` sample contract, sentinel grep and exit-0 gate are unchanged.

The measurement bullets between here and the CI regression entry were all recorded on the **128×96 map** before HPA-1351 — historical baselines, not current-map numbers.

- **HPA-289 local headless 10 s requested (fortress tree, the content committed as `ee6a32a`):** Godot 4.7.1, macOS 25.6.0 arm64, debug non-e2e extension, `--headless` with `--rendering-method gl_compatibility` — a configured method only: the headless display driver uses the dummy rendering driver and the marker's `adapter=`/`vendor=` fields are empty, so **no GPU rendering occurred** and these are scene-contract runs, not rendered-workload evidence. `GRUS_BENCHMARK_SECONDS=10`, two exit-0 runs with the full `GRUS_BENCHMARK_200` sentinel. Requested 10 wall-clock s produced `duration_s` 19.74 / 19.75 s because one ~10.1 s frame overshot mid-sample (stall cause unverified; `visibility_revision=206` is a fog-change counter, not a clock — the sampled simulated duration is unmeasured): 489 / 485 frames, mean 40.372 / 40.724 ms (p50 7.724 / 7.671, p95 42.124 / 42.586, p99 83.189 / 83.789, max 10,144.203 / 10,179.708; 24.8 / 24.6 fps). Population: live units start 200 (50 human / 150 alien) / min 178 / mean 184.8 / end 178; visible-in-tree min 50 / mean 150.8 / end 177. All **146 buildings** stood at sample end (CoalFurnace:9, CrystalLance:6, FlameTower:10, Gate:4, GunTurret:24, ResearchCenter:1, Wall:92 — no breach claimed for this headless run; the Rust 60-*simulated*-second test owns breach evidence); heat 123 supply / 112 demand / 1.000 efficiency; coal 350 at end (benchmark-seeded 400). Local contract evidence only — not Linux software-GL CI and not the (still missing) Linux hardware reference host. Full evidence, including the fixed-defense balance guard and the catalogue tuning pass, lives in [docs/hpa-289-survival-balance-evidence.md](docs/hpa-289-survival-balance-evidence.md).
- **HPA-288 local headless 10 seconds (underground tree):** Godot 4.7.1, macOS arm64, debug non-e2e extension, `gl_compatibility`, unchanged `GRUS_BENCHMARK_SECONDS=10` workload: 10.01 s / 544 frames, mean 18.399 ms (p50 7.524, p95 45.887, p99 192.424, max 309.533; 54.4 fps). Live units start 200 / min 163 / mean 182.4 / end 163; visible-in-tree min 72 / mean 95.9 / end 151; visibility revision 240. Exit 0 and full benchmark sentinel, with the existing two-ObjectDB-instance shutdown warning. Slower than the historical HPA-290 sample below, but no same-session pre-feature control was measured, so the difference cannot be attributed to underground. This is not rendered reference-host/Linux-export hardware acceptance.
- **Historical HPA-290, local headless 10 seconds (winter-art tree):** Godot 4.7.1, macOS 26.6.2 arm64, debug non-e2e GDExtension, `gl_compatibility`: 10.01 s / 786 frames, mean 12.735 ms (p50 6.999, p95 37.705, p99 45.184, max 54.072; 78.5 fps). Live units start 200 / min 163 / mean 184.1 / end 163; visible-in-tree min 72 / mean 96.4 / end 162; visibility revision 240. Exit 0 with the complete benchmark marker. Re-measures the replay-free HPA-449 workload after the winter art landed — imported props carry one vertex-colored surface each instead of a material slot per color, the ground samples planar instead of triplanar, and the snow texture ships 1024² VRAM-compressed — and the mean, tail and workload trajectory are level with the superseded baseline. A same-session sibling run under unrelated host load read 20.683 ms mean / 183.913 ms max; that spread is host noise, not a regression signal.
- **Historical HPA-449, local headless 10 seconds (replay-free, superseded):** Godot 4.7.1, macOS 26.6.2 arm64, debug non-e2e GDExtension, `gl_compatibility`: 10.01 s / 771 frames, mean 12.980 ms (p50 6.888, p95 38.281, p99 48.150, max 84.717; 77.0 fps). Live units start 200 / min 163 / mean 184.1 / end 163; visible-in-tree min 72 / mean 96.3 / end 162; visibility revision 240. Exit 0 with the complete benchmark marker. With no scripted replay bursts, max frame time dropped from the replay-era 253–289 ms to 84.7 ms.

The two runs below were recorded **with the scripted order replay** (per-5-second route-planning bursts inside the sampled frames) — their max/p99 largely measured the ~196-route bursts, so they are historical, not current baselines.

- **Historical HPA-449, local headless 10 seconds (scripted-replay era, superseded):** Godot 4.7.1, macOS 26.6.2 arm64, debug non-e2e GDExtension, `gl_compatibility`: 10.00 s / 742 frames, mean 13.483 ms (p95 38.531, p99 54.077, max 253.382; 74.2 fps). Live units start 200 / min 165 / mean 184.6 / end 165; visible-in-tree min 71 / mean 95.9 / end 164. Exit 0 with the complete benchmark marker.
- **Historical HPA-449, rendered 60 seconds on Apple M1 Pro (scripted-replay era, superseded):** same OS/engine/debug extension, project runner, 1920×1080, OpenGL 4.1 Metal compatibility: 60.01 s / 4407 frames, mean 13.616 ms (p95 34.051, p99 52.784, max 288.669; 73.4 fps). Live units start 200 / min/end 150 / mean 155.5; visible-in-tree min/end 0 / mean 20.7. All liveness windows passed and the process exited 0. Fog hides survivors after all defenders die, so this is not a sustained 200-visible-unit render load. It is not the reference Linux release-export hardware-acceptance result. Full build metadata, limitations and regression evidence are in [HPA-449 verification](docs/hpa-449-wave-director-evidence.md).
- **Historical HPA-449, hosted Linux software GL (scripted-replay era, superseded):** [CI run 40366902630](https://github.com/cwchanap/Grus/actions/runs/40366902630) passed all jobs, including actual Linux exports, packaged smoke and exported-game E2E. Its 1920×1080 llvmpipe benchmark measured 10.16 s / 22 frames, mean 461.838 ms (p95 527.300, p99/max 672.910; 2.2 fps), live units 200 → 168 (mean 170.7), visible-in-tree mean 74.6. This is software-renderer CI contract evidence, not reference-host hardware performance.

- **CI regression:** 10 wall-clock seconds (`GRUS_BENCHMARK_SECONDS=10` in the e2e job under Linux xvfb + software GL/llvmpipe at 1920×1080, gated on exit 0 and the `GRUS_BENCHMARK_200 start_units=200` sentinel; the step `timeout` is now 600 s for the measured 256×192 reset cost — see the HPA-1351 entries above — and bounds the whole step process (boot, reset, waits, sample, shutdown), not just the 10 s sample). The sentinel's frame-time fields (mean/p50/p95/p99/max ms, fps) are recorded but carry no threshold — CI enforces no frame-time or FPS gate — and llvmpipe's multi-hundred-ms frames mean the 10 wall-clock seconds cover far fewer than 10 simulated seconds. The fortress-workload CI run passed (run [`41960766950`](https://github.com/cwchanap/Grus/actions/runs/41960766950) on `68271d9`): 200 start units, 146 end buildings, a 10.50 s sample over 18 frames on Mesa llvmpipe — see [docs/hpa-289-survival-balance-evidence.md](docs/hpa-289-survival-balance-evidence.md) §12.
- **Hardware acceptance:** 60 wall-clock seconds on a real-GPU Linux x86_64 reference host, on the release export packaged with the benchmark as its main scene (not the editor/debug project runtime):

```bash
GRUS_MAIN_SCENE=res://scenes/benchmark_200.tscn ./scripts/package_linux_x86_64.sh
GRUS_BENCHMARK_SECONDS=60 dist/grus-linux-x86_64-benchmark_200/Grus.x86_64
```

  **Status: BLOCKED / not run — no suitable hardware host exists.** The macOS headless and software-GL numbers on this page are contract evidence, not substitutes, and verified engineering is not held indefinitely on this external dependency.

- **Historical HPA-449 one-off-order local run (superseded):** on 2026-10-26, Godot 4.7.1, macOS 26.6.2 arm64, headless `gl_compatibility`, debug GDExtension, `GRUS_BENCHMARK_SECONDS=10`: duration 10.00 s / 788 frames, mean 12.693 ms (p50 6.788, p95 37.433, p99 43.329, max 53.920; mean 78.8 fps), visibility revision 236. The real 50-human / 150-alien workload ran with live units start 200 / min 167 / mean 184.8 / end 167 and visible-in-tree units min 73 / mean 95.7 / end 166. The verbose process exited 0 with the benchmark marker; captured stdout also reported two ObjectDB instances at shutdown (`AudioStreamWAV` and `AudioStreamPlaybackWAV`), despite the existing `combat_fx.gd` stop/stream-clear teardown. This run predates scripted replay and is not a current baseline or a Linux release hardware-acceptance result.
- **Historical winter-workload measurements after the combat fixes (HPA-448 runtime-caveats follow-up, 128×96 map) — per-tick sim profile:** the profile behind the earlier ~1 fps, on the same fixture fixture (Apple M1 Pro, macOS, arm64, release and debug builds of `grus-sim`). A scratch test, not kept in the repo, built the fogged benchmark world (`seed_skirmish`, `extend_with_benchmark_workload`, then a `VisibilityMap` inserted and refreshed every tick; the bridge's `seed_match_world` inserts the map *before* the workload commands, an ordering this probe does not reproduce and that is not expected to change per-tick cost) and timed each sim step with `Instant` over 200 ticks. The pre-fix profile was taken in its own session at host load 7–10; the snapshot-only and radius-first variants were alternated over three rounds at load 13–35, repeats within 5%. Before the fix (`163bcc1`), `acquire_target` re-resolved ~202 candidates through per-candidate ECS lookups for each of ~160 attack-moving units every tick, so `step_combat` alone cost **91–92 ms per tick in debug (3.5 ms in release)** against the 50 ms tick budget (82 ms / 2.8 ms on a fog-free world) — consistent with starving the 20 Hz catch-up loop. A per-tick candidate snapshot cut that to **9.3–9.5 ms (0.63–0.66 ms)** fogged, still 3× (debug) to 4–5× (release) the fog-free 3.0 ms (0.15 ms), because every candidate paid a fog lookup; testing the attack-move radius before that lookup brought it to **2.8–3.0 ms (0.135–0.139 ms)**, level with fog-free. `refresh_visibility`, run once per tick, was then the largest sim cost on that tree at 22.2–22.4 ms in debug and 1.4 ms in release (timed directly) and is unchanged by this follow-up.
- **Historical winter-workload measurements — windowed runs, pre-fix vs snapshot-only tree (128×96 map):** same fixture, scene-pinned 1920×1080 window, `gl_compatibility`, `GRUS_BENCHMARK_SECONDS=10`, Apple M1 Pro (macOS, arm64, Godot 4.7.1), real fogged workload, measured in one session on a host shared with unrelated apps (system load average 7–56; no per-run load was logged), so the figures are ranges, not a baseline. Alternating runs of the same benchmark on the pre-fix commit `163bcc1` and the snapshot-only tree (before the radius-first reorder), **debug** GDExtension: pre-fix 10 rendered frames, mean 1032 / 1025 ms (1.0 fps), 200 units live, one fog `Physics interpolation` warning per run; fixed 162 / 236 / 480 frames, mean 62.0 / 42.4 / 20.9 ms (16–48 fps), no warning. **Release** GDExtension on the snapshot-only tree (three runs): 523–675 frames, mean 14.8–19.1 ms (52–67 fps), p95 26–34 ms, max 187–403 ms; no release run exists for the pre-fix tree. Every post-fix run exited 0 with real combat: live units 200 → 188 (mean ≈196–197), visible-in-tree min 88 / mean ≈124–132, moved-unit counts (the log's `stage=active frames=N`, not rendered frames) positive in every window (59–178 in the snapshot-only release run whose windows were inspected). The two pre-fix runs show none of that: 200 units live throughout and a single moved-unit window.
- **Historical winter-workload measurements — windowed runs, final HPA-448 tree (radius-first acquisition, 128×96 map):** same fixture and window, measured afterwards at host load 12–16, three runs each: **debug** 274–285 frames, mean 35.1–36.5 ms (27–28.5 fps), p95 55.6–62.6 ms, max 205–207 ms; **release** 884–897 frames, mean 11.2–11.3 ms (88–90 fps), p95 16.4–16.6 ms, max 128–150 ms. No `Physics interpolation` warning; every run exited 0 with live units 200 → 188 (mean 196.2–197.3) and visible-in-tree min 88 / mean 126.7–129.6; moved-unit windows were 55–178 in the release runs and at least 73 in the debug runs. Host load differed from the session above, so the gain over the snapshot-only figures cannot be attributed to the reorder alone — the per-tick profile is the controlled comparison. Run-to-run spread is host noise and is not characterized further; Linux CI's software-GL benchmark is a separate measurement, and reference-host hardware acceptance remains unmeasured.
- **Historical — pre-fix winter-workload re-baseline (HPA-448, superseded by the bullet above):** measured once on this repo's task-3 tree, before the combat-snapshot fix, in a real macOS window (Apple M1 Pro, arm64, Godot 4.7.1, `gl_compatibility`, **debug** GDExtension build, `GRUS_BENCHMARK_SECONDS=10`, scene-pinned 1920×1080 viewport): `duration_s=10.15`, **10 rendered frames**, mean **1014.781 ms** per frame (p50 1015.560, p95 1112.581, p99 1112.581, max 1112.581, mean 1.0 fps), `visibility_revision=83`. Workload: the session-free mixed 100-vs-100 fixture — 20 Workers / 40 Guards / 40 Riflemen per team on top of the two authored bases, 12 workers per side gathering the authored safe sources two-per-node and every combatant attack-moving the authored midfield waypoint. All 200 units stayed live (min/mean/end 200); the visible-in-tree proxy held at 121 (min/mean/end). Liveness windows passed on unit movement — the log's `stage=active frames=N` field is the moved-unit count, not a rendered-frame count. The ~1 fps cause was later profiled and fixed (see above). The workload changes again in HPA-449; treat these numbers as temporary markers, not a baseline contract.
- **Historical — interim post-AI re-baseline (HPA-445, superseded):** with the economic AI removed, the 60-second benchmark was measured locally (Apple M1 Pro, macOS 26.6.2, arm64; Godot 4.6.2 mono; then-current debug GDExtension build, `gl_compatibility`, headless): 60.01 s / 2343 frames, mean **25.611 ms** per frame (p50 6.263 ms, mean 39.0 fps), live units start 200 / mean 134.2 / end 87, visible-in-tree mean 81.5 (min/end 20). This ran the pre-relayout workload and a different engine version — it is retained as historical evidence only, not a current number. Details in [`docs/hpa-474-mvp-evidence.md`](docs/hpa-474-mvp-evidence.md).

Historical benchmark measurements (the HPA-445 interim post-AI re-baseline and the HPA-474 record) live in [`docs/hpa-474-mvp-evidence.md`](docs/hpa-474-mvp-evidence.md); the HPA-470 numeric baseline table was removed from this file — PR #1 and git history remain its historical record.
