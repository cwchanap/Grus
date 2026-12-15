# HPA-1352 — Starting city wall design

[Linear issue and Board E](https://linear.app/cwchanap/issue/HPA-1352/starting-wall) · [Implementation plan](../plans/2026-12-14-hpa-1352-starting-wall.md)

## Player contract

Every normal match opens on Start with a complete, full-health Team 1 perimeter. Reset and restart restore it for free, including any destroyed segments. The Research Center (RC), four Workers, 30 deposits, stockpile (200 Food, 300 Scrap, 150 Coal, 0 Crystals), population (4/10), heat, wave clock, research, underground and camera defaults stay unchanged. Reuse the existing Wall and Gate models, including the side views already used by the benchmark. No new assets or UI are needed.

The Rust fixture derives the 100×100 boundary from the 4×4 RC footprint midpoint. Each axis spans midpoint − 50 through midpoint + 49 inclusive. Each Gate occupies the higher midpoint cell on its side, facing an alien entry. On the current 256×192 battlefield the center is (128,96), giving x = 78…177 and y = 46…145. The north and south Gates share x = 128, and the east and west Gates share y = 96. These are checks on the derivation. The fixture remains the only source of layout coordinates.

| Starting building | Count | HP per segment | Scrap charged |
| --- | ---: | ---: | ---: |
| Wall | 392 | 2,400 | 0 |
| Gate | 4 | 600 | 0 |

The 396 segments would cost 4,040 Scrap through normal construction. Workers can cross Gates both ways to gather outside. Both kinds block aliens. The director ranks reachable structures by footprint distance and then building ID. Entry alignment puts the Gate or nearby Walls in the path of the first attackers. The weaker Gate will often fall first, but actual spawn offsets and combat decide which segment breaks. Use ordinary AttackMove, damage, death, map revision and retargeting throughout.

Completed buildings reveal the surrounding band at Start. The RC, Gates, and deposits 20 and 21 are Visible. Scout deposit 14 and distant entry anchors remain Unexplored. The radius-10 vision from adjacent segments can overlap after a breach. Use the existing cached building vision and normal fog, minimap, selection and placement paths.

## Seeding and reset

Keep `seed_skirmish` as the bare base with allocator counters (5, 2, 31). Existing isolated tests, including same-tick core attacks, keep their current setup. Add `seed_survival` to call it and then place the perimeter. Use this entry point for normal boot, reset, restart, the survival balance test and tests of the walled match.

Represent the interior as a 98×98 `Footprint` inset one cell from the boundary. Extract `seed_wall_ring(world, map, interior, gates)` from the benchmark loop. Walk `interior.perimeter_cells()` in row-major order, visiting each corner once. Each cell goes through `spawn_completed_building` for Team 1 with the kind selected by gate membership. This handles occupancy, IDs, indexing and completion. The RC keeps ID 1, the ring gets IDs 2…397 and the next paid building gets 398. Use the same helper with the benchmark's own inset footprint and gate list, preserving its spawn order.

Expose `survival_building_count()` beside `benchmark_building_count()` in Rust and on the bridge. Each count uses its own interior's perimeter length plus the other authored buildings. Rust tests independently pin geometry and counts. Godot compares settled views with the expected Rust count and locates Gates from live metadata. Keep `map_layout_snapshot` unchanged.

Pass the seed function to the bridge's shared `seed_match_world`. Preserve the setup guard and reset teardown.

- Normal setup and reset use `seed_survival` before the initial visibility refresh, then enter Start. Restart clears previous exploration, commands and damaged views.
- Benchmark reset uses `seed_skirmish`, refreshes visibility and then calls `extend_with_benchmark_workload` without a MatchSession. It retains the 26×24 fortress, 146 buildings, 400 Coal, 50 humans and 150 aliens at wave 100. It never creates the starting perimeter.

## Breach, performance and balance

As soon as the seed works, run the no-input breach journey and fixed-defense balance guard together in Rust. Record first contact, segment loss, interior entry and alien-caused Defeat relative to wave one. Entry may happen on the destruction tick. In Godot, stage the scout beyond the starting wall’s vision and the Guards near the North Gate. Preserve the real Result and Restart journey. Identify paid defenses by new IDs and footprint so a seeded segment can never satisfy a placement or inner-breach check. The [plan](../plans/2026-12-14-hpa-1352-starting-wall.md) defines the wait budgets and evidence.

Use the existing batch-local `ReachabilityCache` in launch and retry. A CI test bounds calls and expanded nodes for a sealed 150-alien launch, then checks retry after a breach. Allow for the first failed A* search, the component flood and the successful routes to the perimeter. Report release launch time in Rust separately from the rendered launch frame in survival. The 200-unit benchmark samples a different fortress after warm-up. Investigate further only on evidence of a stall. Keep the existing target selection and validate any cache change across map revisions and resets.

Check balance in two ways on the walled fixture.

- The fixed defense adds 41 Walls, one Gate and two Gun Turrets for 441 buildings. Both turrets must fire by the wave-11 checkpoint, the core must survive that checkpoint, and the match must end in Defeat before wave 40 launches.
- Use the existing full-match UAT bot to check Victory through production commands in 38–45 simulated minutes (2,280–2,700 seconds). Locate the runner up front and record its strategy, including extra walls. If unavailable, flag the missing evidence and keep bot development outside this ticket. Neither a loss nor an unavailable runner justifies adjusting balance. Tune only after a measured out-of-range win.

## Acceptance

In this single PR, prove the fixture, traversal, breach and reset contracts, and report pathing, frame time, balance and the unchanged benchmark workload. Require the Rust suite, lint, formatting, 90% simulation coverage, hosted CI, the seven CI Godot smokes, the separate shutdown/restart journey and the exported-build E2E. Run E2E through MCP on one supported platform. Compare a wide view with minimap and a Gate close-up against Linear Board E for scale, gate alignment and camera framing. Check fog against live simulation visibility. Automated assertions cover the full perimeter, breach and restart.
