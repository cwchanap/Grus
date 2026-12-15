use super::*;
use bevy::math::Vec2;
use bevy::prelude::Entity;
use std::collections::HashSet;

use crate::buildings::Building;
use crate::catalog::FURNACE_COAL_PER_SECOND;
use crate::combat::{AttackCooldown, CombatOrder, CombatTarget};
use crate::commands::{UnitIndex, approach_slots};
use crate::economy::{ResourceIndex, ResourceSource, TeamEconomy, WorkerTask};
use crate::ids::IdAllocator;
use crate::map::Footprint;
use crate::movement::{SimPosition, Unit};
use crate::session::{MatchPhase, MatchSession};
use crate::underground::Underground;

/// Phase B pins the authored map geometry to the spec values literally —
/// not derived from the same constants the fixture uses, so a wrong
/// constant flip cannot pass by agreeing with itself: 256×192 cells, the
/// team-1 Research Center anchor at (126,94) with its 4×4 footprint
/// centered on (128,96), the four cardinal entry anchors, and one fog
/// state per cell (49,152).
#[test]
fn central_research_center_centers_on_the_map_midpoint() {
    assert_eq!((MAP_WIDTH, MAP_HEIGHT), (256, 192));
    let fixture = MapFixture::battlefield();
    assert_eq!((fixture.map.width(), fixture.map.height()), (256, 192));

    let start = MapFixture::team_starts()
        .into_iter()
        .find(|start| start.team == TeamId(1))
        .expect("an authored team-1 start");
    assert_eq!(start.research_center_anchor, GridPos::new(126, 94));
    let center = Footprint::new(start.research_center_anchor, 4, 4).center();
    assert_eq!(center, Vec2::new(128.0, 96.0));

    assert_eq!(
        ENTRY_ZONES.map(|(zone, anchor)| (zone, anchor)),
        [
            (EntryZone::North, GridPos::new(128, 0)),
            (EntryZone::East, GridPos::new(255, 96)),
            (EntryZone::South, GridPos::new(128, 191)),
            (EntryZone::West, GridPos::new(0, 96)),
        ]
    );

    // Fog coverage is one state per map cell: 256×192 = 49,152.
    let mut world = World::new();
    let mut map = fixture.map.clone();
    seed_skirmish(&mut world, &mut map, &fixture);
    world.insert_resource(crate::visibility::VisibilityMap::default());
    crate::visibility::refresh_visibility(&mut world, &map);
    let visibility = world.resource::<crate::visibility::VisibilityMap>();
    assert_eq!(
        visibility
            .packed_cell_states(TeamId(1), map.width(), map.height())
            .len(),
        49_152
    );
}

/// The `RUINS` table is the ONLY authored blocker source: a fresh
/// battlefield must block exactly the union of its rectangles — nothing
/// more, nothing less, and every rect min/max in bounds.
#[test]
fn ruins_are_the_only_authored_blocked_cells() {
    let map = MapFixture::battlefield().map;

    let mut ruined: HashSet<GridPos> = HashSet::new();
    for (min, max) in RUINS {
        assert!(
            map.in_bounds(*min) && map.in_bounds(*max),
            "ruin rect {min:?}..={max:?} leaves the battlefield"
        );
        for y in min.y..=max.y {
            for x in min.x..=max.x {
                ruined.insert(GridPos::new(x, y));
            }
        }
    }

    for y in 0..map.height() {
        for x in 0..map.width() {
            let cell = GridPos::new(x, y);
            assert_eq!(
                map.is_walkable(cell),
                !ruined.contains(&cell),
                "cell {cell:?}: walkability and the RUINS table disagree"
            );
        }
    }
}

/// Ruins decorate the outskirts of the central city: they may not sit on
/// any authored start, worker, resource, or benchmark staging region, and
/// the central construction/gather ring around the city stays clear.
#[test]
fn ruins_avoid_every_authored_occupant_and_staging_region() {
    let fixture = MapFixture::battlefield();
    let starts = MapFixture::team_starts();
    let mut off_limits: HashSet<GridPos> = starts
        .iter()
        .flat_map(|start| Footprint::new(start.research_center_anchor, 4, 4).cells())
        .chain(starts.iter().flat_map(|start| start.workers))
        .chain(fixture.resources.iter().map(|spawn| spawn.cell))
        .collect();
    // The fortress-interior staging scan (one cell inside the wall ring).
    for y in (BENCHMARK_WALL_MIN.y + 1)..BENCHMARK_WALL_MAX.y {
        for x in (BENCHMARK_WALL_MIN.x + 1)..BENCHMARK_WALL_MAX.x {
            off_limits.insert(GridPos::new(x, y));
        }
    }
    // The city's own construction/gather ring: a generous rectangle around
    // the midpoint that holds the base, its safe sources, and build sites —
    // derived as core-relative offsets (−10..=+13 east, −8..=+12 south of
    // the Research Center anchor) so it follows the city on any map size.
    let core_anchor = starts[0].research_center_anchor;
    for dy in -8..=12 {
        for dx in -10..=13 {
            off_limits.insert(GridPos::new(core_anchor.x + dx, core_anchor.y + dy));
        }
    }
    // The future wall's boundary ring: HPA-1352 owns those cells, so no
    // ruin may sit on them either.
    off_limits.extend(future_wall_perimeter());

    for (min, max) in RUINS {
        for y in min.y..=max.y {
            for x in min.x..=max.x {
                let cell = GridPos::new(x, y);
                assert!(
                    !off_limits.contains(&cell),
                    "ruin cell {cell:?} overlaps authored geometry or staging"
                );
            }
        }
    }
}

/// Every map border reaches the city, and blocking one route cell leaves an
/// alternate route.
#[test]
fn battlefield_connects_every_entry_lane_to_the_city() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map;
    let starts = MapFixture::team_starts();
    // Block the seeded Research Centers the way the runtime seed does, so
    // routes must skirt the actual building footprints.
    for start in &starts {
        for cell in Footprint::new(start.research_center_anchor, 4, 4).cells() {
            map.set_blocked(cell, true);
        }
    }
    for resource in &fixture.resources {
        map.set_blocked(resource.cell, true);
    }

    let city = starts
        .iter()
        .find(|start| start.team == TeamId(1))
        .expect("the central city start");
    // A free west-face cell immediately beside the central Research Center.
    let city_gate = GridPos::new(
        city.research_center_anchor.x - 1,
        city.research_center_anchor.y + 1,
    );
    assert!(map.is_walkable(city_gate));

    // Border probes derive from the map dimensions independently of the
    // ENTRY_ZONES table (the zone anchors get their own reachability test).
    let east_edge = GridPos::new(MAP_WIDTH - 1, MAP_HEIGHT / 2);
    for (name, border) in [
        ("west", GridPos::new(0, MAP_HEIGHT / 2)),
        ("east", east_edge),
        ("north", GridPos::new(MAP_WIDTH / 2, 0)),
        ("south", GridPos::new(MAP_WIDTH / 2, MAP_HEIGHT - 1)),
    ] {
        assert!(map.is_walkable(border), "{name} border probe is blocked");
        assert!(
            map.find_path(TeamId(2), border, city_gate).is_some(),
            "no path from the {name} border to the central city"
        );
    }

    // One blocked cell on the east entry route must leave an alternate
    // route through the open field.
    let route = map
        .find_path(city.team, city.workers[0], east_edge)
        .expect("the east entry route exists");
    let interior = route[route.len() / 2];
    assert!(interior != city.workers[0] && interior != east_edge);
    assert!(map.set_blocked(interior, true));
    let alternate = map
        .find_path(city.team, city.workers[0], east_edge)
        .expect("an alternate route must exist");
    assert!(!alternate.contains(&interior));
}

#[test]
fn authored_alien_entry_zones_reach_the_central_research_center() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map;
    for start in MapFixture::team_starts() {
        for cell in Footprint::new(start.research_center_anchor, 4, 4).cells() {
            map.set_blocked(cell, true);
        }
    }
    for resource in &fixture.resources {
        map.set_blocked(resource.cell, true);
    }

    let core = MapFixture::team_starts()
        .into_iter()
        .find(|start| start.team == TeamId(1))
        .expect("the central team-1 start");
    let core_slots = approach_slots(
        &map,
        Footprint::new(core.research_center_anchor, 4, 4),
        &HashSet::new(),
        usize::MAX,
    );
    assert!(!core_slots.is_empty(), "the core has no walkable perimeter");

    for (zone, anchor) in ENTRY_ZONES {
        assert!(
            map.is_walkable(anchor),
            "{zone:?} anchor {anchor:?} is blocked"
        );
        assert!(
            core_slots
                .iter()
                .any(|slot| map.find_path(TeamId(2), anchor, *slot).is_some()),
            "{zone:?} anchor {anchor:?} cannot reach the core perimeter"
        );
    }
}

/// The future 100×100 wall's boundary ring — the wall-line cells of the
/// square centered on the map midpoint with inclusive corners at
/// center−50..=center+49 (x 78..177, y 46..145 on this map). Only the
/// boundary is reserved for HPA-1352: the interior stays buildable and the
/// exterior stays open, so this is a perimeter exclusion — not a ring
/// helper, occupancy rule, or Gate convention.
fn future_wall_perimeter() -> HashSet<GridPos> {
    let cx = MAP_WIDTH / 2;
    let cy = MAP_HEIGHT / 2;
    let mut cells = HashSet::new();
    for y in (cy - 50)..=(cy + 49) {
        cells.insert(GridPos::new(cx - 50, y));
        cells.insert(GridPos::new(cx + 49, y));
    }
    for x in (cx - 50)..=(cx + 49) {
        cells.insert(GridPos::new(x, cy - 50));
        cells.insert(GridPos::new(x, cy + 49));
    }
    cells
}

/// Team-kind census over the live `UnitIndex` — counts only.
fn units_of_kind(world: &World, team: TeamId, kind: UnitKind) -> usize {
    sorted_unit_ids(world, team, |unit| unit.kind == kind).len()
}

fn side_present(world: &World, team: TeamId) -> bool {
    let unit_present = world.get_resource::<UnitIndex>().is_some_and(|index| {
        index.iter().any(|(_, entity)| {
            world
                .get::<Unit>(*entity)
                .is_some_and(|unit| unit.team == team)
        })
    });
    unit_present
        || world.get_resource::<BuildingIndex>().is_some_and(|index| {
            index.iter().any(|(_, entity)| {
                world
                    .get::<Building>(*entity)
                    .is_some_and(|building| building.team == team)
            })
        })
}

fn window_activity(world: &mut World, map: &mut GridMap) -> (bool, u64) {
    let positions: std::collections::HashMap<_, _> = world
        .resource::<UnitIndex>()
        .iter()
        .map(|(id, entity)| (*id, world.get::<SimPosition>(*entity).unwrap().current))
        .collect();
    let strikes = world
        .get_resource::<crate::combat::CombatEventTotal>()
        .map_or(0, |total| total.0);
    for _ in 0..20 {
        crate::tick::step_tick(world, map, SIM_STEP_SECONDS);
    }
    let moving = world.resource::<UnitIndex>().iter().any(|(id, entity)| {
        positions.get(id).is_some_and(|before| {
            before.distance(world.get::<SimPosition>(*entity).unwrap().current) > 0.05
        })
    });
    let new_strikes = world
        .get_resource::<crate::combat::CombatEventTotal>()
        .map_or(0, |total| total.0);
    (moving, new_strikes.saturating_sub(strikes))
}

fn quiet_window_passes(moving: bool, strikes_delta: u64, world: &World) -> bool {
    moving
        || strikes_delta > 0
        || !side_present(world, TeamId(1))
        || !side_present(world, TeamId(2))
}

#[test]
fn benchmark_workload_uses_the_shared_director_for_150_aliens_and_50_defenders() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();

    seed_skirmish(&mut world, &mut map, &fixture);
    extend_with_benchmark_workload(&mut world, &mut map);

    assert_eq!(units_of_kind(&world, TeamId(1), UnitKind::Worker), 4);
    assert_eq!(units_of_kind(&world, TeamId(1), UnitKind::Guard), 23);
    assert_eq!(units_of_kind(&world, TeamId(1), UnitKind::Rifleman), 23);
    let alien_count = [
        UnitKind::Swarmer,
        UnitKind::Spitter,
        UnitKind::Brute,
        UnitKind::Behemoth,
    ]
    .into_iter()
    .map(|kind| units_of_kind(&world, TeamId(2), kind))
    .sum::<usize>();
    assert_eq!(alien_count, 150);
    assert_eq!(world.resource::<TeamEconomy>().0.len(), 1);
    assert!(world.resource::<TeamEconomy>().0.contains_key(&TeamId(1)));
    assert_eq!(world.resource::<UnitIndex>().iter().count(), 200);

    // IDs flowed only through the allocator: 4 authored + 46 defenders + 150 aliens.
    assert_eq!(world.resource::<IdAllocator>().next_unit, 201);

    let mut worker_sources: Vec<(UnitId, ResourceId)> = world
        .resource::<UnitIndex>()
        .iter()
        .filter_map(|(id, entity)| match world.get::<WorkerTask>(*entity)? {
            WorkerTask::ToSource { source, .. } | WorkerTask::Gathering { source } => {
                Some((*id, *source))
            }
            _ => None,
        })
        .collect();
    worker_sources.sort_unstable_by_key(|(id, _)| *id);
    assert_eq!(
        worker_sources,
        vec![
            (UnitId(1), ResourceId(1)),
            (UnitId(2), ResourceId(2)),
            (UnitId(3), ResourceId(3)),
            (UnitId(4), ResourceId(4)),
        ],
        "benchmark workers must receive safe sources in stable unit-ID order"
    );

    // The human Research Center now stands inside a completed fortress;
    // all 30 sources survive.
    let buildings_of_kind = |world: &World, kind: BuildingKind| {
        world
            .resource::<BuildingIndex>()
            .iter()
            .filter(|(_, entity)| {
                world
                    .get::<Building>(**entity)
                    .is_some_and(|building| building.kind == kind)
            })
            .count()
    };
    let ring_width = (BENCHMARK_WALL_MAX.x - BENCHMARK_WALL_MIN.x + 1) as usize;
    let ring_height = (BENCHMARK_WALL_MAX.y - BENCHMARK_WALL_MIN.y + 1) as usize;
    let wall_cells = 2 * (ring_width + ring_height) - 4 - BENCHMARK_GATES.len();
    assert_eq!(buildings_of_kind(&world, BuildingKind::ResearchCenter), 1);
    assert_eq!(buildings_of_kind(&world, BuildingKind::Wall), wall_cells);
    assert_eq!(
        buildings_of_kind(&world, BuildingKind::Gate),
        BENCHMARK_GATES.len()
    );
    assert_eq!(
        buildings_of_kind(&world, BuildingKind::GunTurret),
        BENCHMARK_GUN_ANCHORS.len()
    );
    assert_eq!(
        buildings_of_kind(&world, BuildingKind::FlameTower),
        BENCHMARK_FLAME_ANCHORS.len()
    );
    assert_eq!(
        buildings_of_kind(&world, BuildingKind::CrystalLance),
        BENCHMARK_LANCE_ANCHORS.len()
    );
    assert_eq!(
        buildings_of_kind(&world, BuildingKind::CoalFurnace),
        BENCHMARK_FURNACE_ANCHORS.len()
    );
    assert_eq!(world.resource::<BuildingIndex>().iter().count(), 146);
    assert_eq!(world.resource::<IdAllocator>().next_building, 147);
    let building_ids: HashSet<BuildingId> = world
        .resource::<BuildingIndex>()
        .iter()
        .map(|(id, _)| *id)
        .collect();
    assert_eq!(building_ids.len(), 146, "building IDs must be unique");
    let unit_ids: HashSet<UnitId> = world
        .resource::<UnitIndex>()
        .iter()
        .map(|(id, _)| *id)
        .collect();
    assert_eq!(unit_ids.len(), 200, "unit IDs must be unique");

    for (_, entity) in world.resource::<BuildingIndex>().iter() {
        let building = world.get::<Building>(*entity).expect("indexed building");
        let spec = building_spec(building.kind);
        let footprint = world.get::<Footprint>(*entity).expect("building footprint");
        assert_eq!(
            (footprint.width, footprint.height),
            (spec.width, spec.height),
            "{:?} footprint differs from its catalogue spec",
            building.kind
        );
        if spec.combat.is_some() {
            assert!(
                world.get::<AttackCooldown>(*entity).is_some(),
                "{:?} lacks its completion-granted AttackCooldown",
                building.kind
            );
        }
        for cell in footprint.cells() {
            assert!(
                map.in_bounds(cell) && !map.is_walkable(cell),
                "{:?} cell {cell:?} is not blocked",
                building.kind
            );
            if building.kind == BuildingKind::Gate {
                assert!(map.is_traversable_for(TeamId(1), cell));
                assert!(!map.is_traversable_for(TeamId(2), cell));
            }
        }
    }

    let coal = world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile.coal;
    assert!(coal >= 400, "benchmark-only coal must fuel the fortress");
    assert!(
        coal as f32 > BENCHMARK_FURNACE_ANCHORS.len() as f32 * FURNACE_COAL_PER_SECOND * 60.0,
        "coal {coal} cannot fuel nine furnaces for the full 60-second sample"
    );

    crate::heat::step_heat(&mut world, SIM_STEP_SECONDS);
    let heat = *world.resource::<HeatState>();
    assert_eq!(
        heat.supply,
        building_spec(BuildingKind::ResearchCenter).heat_supply
            + BENCHMARK_FURNACE_ANCHORS.len() as u32
                * building_spec(BuildingKind::CoalFurnace).heat_supply
    );
    assert_eq!(
        heat.demand,
        building_spec(BuildingKind::ResearchCenter).heat_demand
            + BENCHMARK_GUN_ANCHORS.len() as u32
                * building_spec(BuildingKind::GunTurret).heat_demand
            + BENCHMARK_FLAME_ANCHORS.len() as u32
                * building_spec(BuildingKind::FlameTower).heat_demand
            + BENCHMARK_LANCE_ANCHORS.len() as u32
                * building_spec(BuildingKind::CrystalLance).heat_demand
    );
    assert_eq!(crate::heat::surface_efficiency(&world), 1.0);

    // The authored standalone resources are untouched.
    assert_eq!(world.resource::<ResourceIndex>().iter().count(), 30);

    // Every added unit stands in bounds on a walkable (non-authored-blocked)
    // cell — staging never parks a unit inside terrain, a Research Center or a
    // resource.
    for (_, entity) in world.resource::<UnitIndex>().iter() {
        let position = world.get::<SimPosition>(*entity).unwrap().current;
        let cell = map.world_to_cell(position);
        assert!(
            map.in_bounds(cell) && map.is_walkable(cell),
            "unit at {position:?} sits on invalid cell {cell:?}"
        );
    }

    let attack_movers = world
        .resource::<UnitIndex>()
        .iter()
        .filter(|(_, entity)| {
            matches!(
                world.get::<CombatOrder>(**entity),
                Some(CombatOrder::AttackMove { .. })
            )
        })
        .count();
    assert_eq!(
        attack_movers, 196,
        "all 46 defenders and 150 aliens have accepted AttackMove orders"
    );
    assert_eq!(
        world
            .resource::<UnitIndex>()
            .iter()
            .filter(|(_, entity)| matches!(
                world.get::<WorkerTask>(**entity),
                Some(WorkerTask::ToSource { .. } | WorkerTask::Gathering { .. })
            ))
            .count(),
        4,
        "the four human Workers have accepted real Gather orders"
    );
    assert_eq!(world.resource::<WaveState>().next_wave, 101);
}

const BENCHMARK_LIVE_ALIEN_FLOOR: usize = 100;

#[test]
fn benchmark_workload_keeps_real_activity_for_the_sixty_second_sample() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    world.insert_resource(crate::visibility::VisibilityMap::default());
    crate::visibility::refresh_visibility(&mut world, &map);
    extend_with_benchmark_workload(&mut world, &mut map);

    let initial_revision = map.revision();

    crate::heat::step_heat(&mut world, SIM_STEP_SECONDS);
    assert_eq!(
        crate::heat::surface_efficiency(&world),
        1.0,
        "the fueled fortress must open the sample at full surface efficiency"
    );

    let mut breach: Option<(usize, u64, u64)> = None;
    let mut tower_shot_seconds: HashSet<usize> = HashSet::new();
    // Snapshot the authored perimeter once: this world only ever destroys
    // buildings, so a Wall/Gate id absent from `Building` next tick was
    // destroyed this tick — no need to rebuild the census every step.
    let mut perimeter_alive: std::collections::HashMap<BuildingId, (Entity, Vec<GridPos>)> = world
        .resource::<BuildingIndex>()
        .iter()
        .filter(|(_, entity)| {
            world.get::<Building>(**entity).is_some_and(|building| {
                matches!(building.kind, BuildingKind::Wall | BuildingKind::Gate)
            })
        })
        .map(|(id, entity)| {
            (
                *id,
                (
                    *entity,
                    world
                        .get::<Footprint>(*entity)
                        .expect("perimeter footprint")
                        .cells(),
                ),
            )
        })
        .collect();
    for second in 1..=60 {
        let positions: std::collections::HashMap<_, _> = world
            .resource::<UnitIndex>()
            .iter()
            .map(|(id, entity)| (*id, world.get::<SimPosition>(*entity).unwrap().current))
            .collect();
        let strikes = world
            .get_resource::<crate::combat::CombatEventTotal>()
            .map_or(0, |total| total.0);
        for _ in 0..20 {
            let revision_before = map.revision();
            crate::tick::step_tick(&mut world, &mut map, SIM_STEP_SECONDS);
            if let Some(events) = world.get_resource::<crate::combat::CombatEvents>()
                && events
                    .0
                    .iter()
                    .any(|event| matches!(event.attacker, CombatTarget::Building(_)))
            {
                tower_shot_seconds.insert(second);
            }
            let destroyed: Vec<BuildingId> = perimeter_alive
                .iter()
                .filter(|(_, (entity, _))| world.get::<Building>(*entity).is_none())
                .map(|(id, _)| *id)
                .collect();
            for id in destroyed {
                let (_, cells) = perimeter_alive
                    .remove(&id)
                    .expect("perimeter snapshot entry");
                assert!(
                    map.revision() > revision_before,
                    "perimeter building {id:?} vanished at second {second} \
                     without advancing the map revision"
                );
                for cell in cells {
                    assert!(
                        map.in_bounds(cell) && map.is_walkable(cell),
                        "perimeter building {id:?} destroyed at second \
                         {second} left {cell:?} blocked"
                    );
                }
                if breach.is_none() {
                    breach = Some((second, revision_before, map.revision()));
                }
            }
        }
        let moving = world.resource::<UnitIndex>().iter().any(|(id, entity)| {
            positions.get(id).is_some_and(|before| {
                before.distance(world.get::<SimPosition>(*entity).unwrap().current) > 0.05
            })
        });
        let new_strikes = world
            .get_resource::<crate::combat::CombatEventTotal>()
            .map_or(0, |total| total.0);
        let humans = world
            .resource::<UnitIndex>()
            .iter()
            .filter(|(_, entity)| world.get::<Unit>(**entity).unwrap().team == TeamId(1))
            .count();
        let aliens = world
            .resource::<UnitIndex>()
            .iter()
            .filter(|(_, entity)| world.get::<Unit>(**entity).unwrap().team == TeamId(2))
            .count();
        // A contested second must show movement or combat; a side stays
        // contested while any of its units or buildings survive — once a
        // side is fully extinct, quiet is the real end state rather than a
        // frozen sim.
        assert!(
            quiet_window_passes(moving, new_strikes - strikes, &world),
            "benchmark went idle at second {second}: humans={humans}, aliens={aliens}, live={}, buildings={}",
            world.resource::<UnitIndex>().iter().count(),
            world.resource::<BuildingIndex>().iter().count(),
        );
    }

    assert!(
        tower_shot_seconds.contains(&60),
        "no tower fired during the final simulated second (fired: {tower_shot_seconds:?})"
    );
    assert_eq!(
        crate::heat::surface_efficiency(&world),
        1.0,
        "the fortress must still run at full surface efficiency after the sample"
    );
    let (breach_second, pre_breach_revision, breach_revision) =
        breach.expect("the horde never breached the perimeter inside the sample");
    assert!(
        breach_revision > initial_revision && breach_revision > pre_breach_revision,
        "the second-{breach_second} breach must advance the map revision \
         ({initial_revision} -> {pre_breach_revision} -> {breach_revision})"
    );
    let live_aliens = world
        .resource::<UnitIndex>()
        .iter()
        .filter(|(_, entity)| world.get::<Unit>(**entity).unwrap().team == TeamId(2))
        .count();
    assert!(
        live_aliens >= BENCHMARK_LIVE_ALIEN_FLOOR,
        "only {live_aliens} live aliens at t=60 — below the measured floor \
         {BENCHMARK_LIVE_ALIEN_FLOOR} (breach at second {breach_second}, \
         revision {initial_revision} -> {breach_revision}, \
         tower seconds {tower_shot_seconds:?})"
    );
}

#[test]
fn liveness_window_stays_contested_while_a_team_one_building_survives() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    world.insert_resource(MatchSession {
        phase: MatchPhase::Paused,
    });

    let unit_entities: Vec<Entity> = world
        .resource::<UnitIndex>()
        .iter()
        .map(|(_, entity)| *entity)
        .collect();
    for entity in unit_entities {
        crate::combat::destroy_unit(&mut world, entity);
    }
    let building_entities: Vec<Entity> = world
        .resource::<BuildingIndex>()
        .iter()
        .map(|(_, entity)| *entity)
        .collect();
    for entity in building_entities {
        crate::combat::destroy_building(&mut world, &mut map, entity);
    }
    spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::GunTurret,
        GridPos::new(90, 80),
    );
    let alien_id = world.resource_mut::<IdAllocator>().allocate_unit();
    spawn_unit(
        &mut world,
        alien_id,
        TeamId(2),
        Vec2::new(0.5, 0.5),
        UnitKind::Swarmer,
        unit_spec(UnitKind::Swarmer).speed,
    );

    let live_of = |team: TeamId| {
        world
            .resource::<UnitIndex>()
            .iter()
            .filter(|(_, entity)| {
                world
                    .get::<Unit>(**entity)
                    .is_some_and(|unit| unit.team == team)
            })
            .count()
    };
    assert_eq!(live_of(TeamId(1)), 0, "no live team-1 units remain");
    assert_eq!(live_of(TeamId(2)), 1, "one live alien");
    assert_eq!(
        world
            .resource::<BuildingIndex>()
            .iter()
            .filter(|(_, entity)| {
                world
                    .get::<Building>(**entity)
                    .is_some_and(|building| building.team == TeamId(1))
            })
            .count(),
        1,
        "exactly one team-1 building survives"
    );
    let (moving, strikes_delta) = window_activity(&mut world, &mut map);
    assert!(
        !moving && strikes_delta == 0,
        "the paused window must be quiet: moved={moving}, strikes={strikes_delta}"
    );
    assert!(
        !quiet_window_passes(moving, strikes_delta, &world),
        "zero human units + surviving turret + live aliens + no activity \
         must still fail the liveness window"
    );

    let turret = world
        .resource::<BuildingIndex>()
        .iter()
        .map(|(_, entity)| *entity)
        .next()
        .expect("the surviving turret");
    crate::combat::destroy_building(&mut world, &mut map, turret);
    assert!(!side_present(&world, TeamId(1)) && side_present(&world, TeamId(2)));
    let (moving, strikes_delta) = window_activity(&mut world, &mut map);
    assert!(
        quiet_window_passes(moving, strikes_delta, &world),
        "a quiet window with team 1 fully extinct must pass: moved={moving}, strikes={strikes_delta}"
    );
}

/// The human reinforcements stage on unique cells clear of authored workers.
#[test]
fn benchmark_staging_cells_are_free_unique_and_clear_of_authored_occupancy() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    // The runtime scan runs after the whole fortress has claimed its
    // footprints — mirror that order so tower, furnace and ring cells
    // count as blocked exactly as they do at spawn time.
    seed_benchmark_fortress(&mut world, &mut map);

    let authored_units: HashSet<GridPos> = MapFixture::team_starts()
        .iter()
        .flat_map(|start| start.workers)
        .collect();

    let cells = benchmark_staging_cells(&map);
    assert_eq!(cells.len(), BENCHMARK_REINFORCEMENTS);
    let unique: HashSet<GridPos> = cells.iter().copied().collect();
    assert_eq!(unique.len(), cells.len(), "staging cells must be unique");
    for cell in &cells {
        assert!(map.in_bounds(*cell) && map.is_walkable(*cell));
        assert!(
            !authored_units.contains(cell),
            "staging cell {cell:?} coincides with an authored worker"
        );
    }
}

/// The authored human build anchors live on the `TeamStart` table itself:
/// Barracks/Depot slots equal the table fields and stay clear of authored
/// occupants and resources.
#[test]
fn authored_anchor_accessors_read_the_team_start_table() {
    let fixture = MapFixture::battlefield();
    let map = &fixture.map;
    let starts = MapFixture::team_starts();
    let occupied: HashSet<GridPos> = starts
        .iter()
        .flat_map(|start| Footprint::new(start.research_center_anchor, 4, 4).cells())
        .chain(starts.iter().flat_map(|start| start.workers))
        .chain(fixture.resources.iter().map(|spawn| spawn.cell))
        .collect();

    for start in &starts {
        assert_eq!(
            MapFixture::barracks_anchor(start.team),
            start.barracks_anchor,
            "barracks_anchor must read the TeamStart table"
        );
        assert_eq!(
            MapFixture::depot_anchor(start.team),
            start.depot_anchor,
            "depot_anchor must read the TeamStart table"
        );
        for (name, anchor, spec) in [
            (
                "barracks",
                start.barracks_anchor,
                building_spec(BuildingKind::Barracks),
            ),
            (
                "depot",
                start.depot_anchor,
                building_spec(BuildingKind::Depot),
            ),
        ] {
            for cell in Footprint::new(anchor, spec.width, spec.height).cells() {
                assert!(
                    map.in_bounds(cell) && map.is_walkable(cell) && !occupied.contains(&cell),
                    "team {:?} {name} cell {cell:?} must be in-bounds, walkable and clear",
                    start.team
                );
            }
        }
    }
}

#[test]
fn authored_team_and_resource_cells_are_in_bounds() {
    let map = MapFixture::battlefield().map;
    let resources = RESOURCES.iter().copied();

    for start in MapFixture::team_starts() {
        for cell in Footprint::new(start.research_center_anchor, 4, 4).cells() {
            assert!(
                map.in_bounds(cell),
                "research center cell {cell:?} out of bounds"
            );
        }
        for cell in start.workers {
            assert!(map.in_bounds(cell), "worker cell {cell:?} out of bounds");
        }
    }
    for resource in resources {
        assert!(
            map.in_bounds(resource.cell),
            "resource {:?} out of bounds",
            resource.cell
        );
    }
}

/// Every authored resource cell is unique and avoids the seeded
/// buildings, the worker starts, and the ruins table.
#[test]
fn resources_never_overlap_buildings_workers_or_ruins() {
    let starts = MapFixture::team_starts();
    let research_center_cells: HashSet<GridPos> = starts
        .iter()
        .flat_map(|start| Footprint::new(start.research_center_anchor, 4, 4).cells())
        .collect();
    let worker_cells: HashSet<GridPos> = starts.iter().flat_map(|start| start.workers).collect();
    let ruin_cells: HashSet<GridPos> = RUINS
        .iter()
        .flat_map(|(min, max)| {
            (min.y..=max.y).flat_map(|y| (min.x..=max.x).map(move |x| GridPos::new(x, y)))
        })
        .collect();
    let resources = RESOURCES.iter().copied();

    let mut seen: HashSet<GridPos> = HashSet::new();
    for resource in resources {
        assert!(seen.insert(resource.cell), "duplicate resource cell");
        assert!(
            !research_center_cells.contains(&resource.cell),
            "resource {:?} overlaps a research center",
            resource.cell
        );
        assert!(
            !worker_cells.contains(&resource.cell),
            "resource {:?} overlaps a worker start",
            resource.cell
        );
        assert!(
            !ruin_cells.contains(&resource.cell),
            "resource {:?} overlaps a ruin",
            resource.cell
        );
    }
}

/// No authored deposit sits on the future 100×100 wall's boundary ring —
/// checked separately from the ruin exclusion above: HPA-1352 owns those
/// cells, so neither ruins nor resources may claim them.
#[test]
fn authored_deposits_keep_the_future_wall_perimeter_clear() {
    let perimeter = future_wall_perimeter();
    for spawn in RESOURCES {
        assert!(
            !perimeter.contains(&spawn.cell),
            "resource {:?} sits on the future wall perimeter",
            spawn.cell
        );
    }
}

/// The inner/outer split the wall perimeter implies: IDs 7–18 are the
/// inner expansion deposits and must sit strictly inside the walled
/// square's interior (inside the corner bounds, never on the boundary),
/// while IDs 19–30 are the exterior clusters and must sit outside the
/// square entirely. Safe-ring IDs 1–6 stay near the core by their own
/// membership test.
#[test]
fn expansion_deposits_respect_the_wall_interior_and_exterior() {
    let perimeter = future_wall_perimeter();
    let min_x = MAP_WIDTH / 2 - 50;
    let max_x = MAP_WIDTH / 2 + 49;
    let min_y = MAP_HEIGHT / 2 - 50;
    let max_y = MAP_HEIGHT / 2 + 49;
    for spawn in RESOURCES {
        let inside_square = spawn.cell.x >= min_x
            && spawn.cell.x <= max_x
            && spawn.cell.y >= min_y
            && spawn.cell.y <= max_y;
        match spawn.id.0 {
            7..=18 => assert!(
                inside_square && !perimeter.contains(&spawn.cell),
                "inner expansion {:?} must sit inside the wall interior",
                spawn.cell
            ),
            19..=30 => assert!(
                !inside_square,
                "exterior deposit {:?} must sit outside the wall square",
                spawn.cell
            ),
            _ => {}
        }
    }
}

/// Safe-source membership is authored on the `TeamStart` table — never an
/// `x < 64` side inference. Each team's six ids must resolve to real
/// source records, cover all three gatherable kinds, and sit near the
/// team's own base.
#[test]
fn safe_source_membership_is_explicit_and_complete() {
    let resources: std::collections::HashMap<ResourceId, ResourceSpawn> =
        RESOURCES.iter().map(|spawn| (spawn.id, *spawn)).collect();

    for start in MapFixture::team_starts() {
        let resolved: Vec<ResourceSpawn> = MapFixture::safe_source_ids(start.team)
            .into_iter()
            .map(|id| {
                *resources
                    .get(&id)
                    .unwrap_or_else(|| panic!("{id:?} not authored"))
            })
            .collect();
        assert_eq!(
            resolved.len(),
            6,
            "team {:?} safe membership must hold six sources",
            start.team
        );
        for kind in [ResourceKind::Food, ResourceKind::Scrap, ResourceKind::Coal] {
            assert!(
                resolved.iter().any(|spawn| spawn.kind == kind),
                "team {:?} safe membership lacks {kind:?}",
                start.team
            );
        }
        // Membership is a set: no id may repeat, and the ids must equal the
        // TeamStart table's own array.
        let unique: HashSet<ResourceId> = resolved.iter().map(|spawn| spawn.id).collect();
        assert_eq!(unique.len(), 6, "safe-source ids repeat");
        assert_eq!(
            unique,
            start.safe_sources.into_iter().collect::<HashSet<_>>(),
            "safe_source_ids must read the TeamStart table"
        );
        // Near the team's own base: every safe source inside vision range
        // of the Research Center's edge.
        let core = Footprint::new(start.research_center_anchor, 4, 4);
        for spawn in resolved {
            let near = core.edge_cells().iter().any(|edge| {
                let dx = edge.x - spawn.cell.x;
                let dy = edge.y - spawn.cell.y;
                dx * dx + dy * dy <= crate::catalog::VISION_RADIUS_CELLS.pow(2)
            });
            assert!(
                near,
                "safe source {:?} is not near team {:?}'s base",
                spawn.cell, start.team
            );
        }
    }
}

#[test]
fn worker_starts_stay_walkable_and_adjacent_to_their_research_center() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map;
    for start in MapFixture::team_starts() {
        for cell in Footprint::new(start.research_center_anchor, 4, 4).cells() {
            map.set_blocked(cell, true);
        }
    }

    for start in MapFixture::team_starts() {
        let footprint = Footprint::new(start.research_center_anchor, 4, 4);
        for cell in start.workers {
            assert!(
                map.is_walkable(cell),
                "worker cell {cell:?} blocked by its research center or the ruins"
            );
            assert!(
                footprint.is_immediately_adjacent(cell),
                "worker cell {cell:?} is not adjacent to its Research Center"
            );
        }
    }
}

/// Legal approaches and drop-offs on the fully seeded map: every authored
/// source keeps a reachable, walkable perimeter cell from its owning
/// team's workers; every drop-off/build anchor keeps a full ring of
/// approach cells. Shared by the bare-seed and walled-seed checks below.
fn assert_every_authored_approach_reachable(map: &GridMap, fixture: &MapFixture) {
    let starts = MapFixture::team_starts();
    let reachable_slots = |team: TeamId, from: GridPos, footprint: Footprint| {
        footprint
            .perimeter_cells()
            .into_iter()
            .filter(|cell| map.is_walkable(*cell))
            .filter(|cell| map.find_path(team, from, *cell).is_some())
            .count()
    };

    // Safe sources: reachable from the owning team's first worker.
    for start in &starts {
        for id in MapFixture::safe_source_ids(start.team) {
            let spawn = fixture
                .resources
                .iter()
                .find(|spawn| spawn.id == id)
                .expect("safe membership resolves");
            let footprint = Footprint::new(spawn.cell, 1, 1);
            let slots = reachable_slots(start.team, start.workers[0], footprint);
            assert!(
                slots >= 3,
                "safe source {:?} keeps only {slots} reachable approach cells",
                spawn.cell
            );
        }
    }

    // Every non-safe deposit — inner expansion clusters, the northwest
    // scout and the four exterior clusters — reachable from the central
    // city's workers.
    let safe: HashSet<ResourceId> = starts
        .iter()
        .flat_map(|start| MapFixture::safe_source_ids(start.team))
        .collect();
    let city_worker = starts[0].workers[0];
    for spawn in fixture
        .resources
        .iter()
        .filter(|spawn| !safe.contains(&spawn.id))
    {
        let footprint = Footprint::new(spawn.cell, 1, 1);
        let slots = reachable_slots(TeamId(1), city_worker, footprint);
        assert!(
            slots >= 3,
            "non-safe source {:?} keeps only {slots} reachable approach cells",
            spawn.cell
        );
    }

    // Drop-offs: each Research Center and each authored Depot anchor keeps
    // a healthy ring of reachable slots.
    for start in &starts {
        let core = Footprint::new(start.research_center_anchor, 4, 4);
        let slots = reachable_slots(start.team, start.workers[0], core);
        assert!(
            slots >= 6,
            "team {:?} Research Center keeps only {slots} reachable drop-off slots",
            start.team
        );
        for (name, anchor, spec) in [
            (
                "barracks",
                start.barracks_anchor,
                building_spec(BuildingKind::Barracks),
            ),
            (
                "depot",
                start.depot_anchor,
                building_spec(BuildingKind::Depot),
            ),
        ] {
            let footprint = Footprint::new(anchor, spec.width, spec.height);
            let slots = reachable_slots(start.team, start.workers[0], footprint);
            assert!(
                slots >= 4,
                "team {:?} {name} site keeps only {slots} reachable approach cells",
                start.team
            );
        }
    }
}

#[test]
fn every_authored_source_and_build_site_keeps_reachable_approaches() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    assert_every_authored_approach_reachable(&map, &fixture);
}

/// The same approach check on the walled seed: every authored source —
/// including all twelve exterior deposits — stays reachable for Team 1,
/// which must cross a Gate to reach the outside clusters.
#[test]
fn walled_seed_keeps_every_authored_approach_reachable_through_the_gates() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_survival(&mut world, &mut map, &fixture);
    assert_every_authored_approach_reachable(&map, &fixture);
}

/// The completed starting wall: exactly the independent
/// `future_wall_perimeter()` boundary, four midpoint Gates, row-major IDs
/// 2..=397 at catalogue HP, the bare seed's state otherwise unchanged, and
/// the first paid placement taking ID 398 at normal cost.
#[test]
fn survival_seed_authors_the_completed_starting_wall_ring() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_survival(&mut world, &mut map, &fixture);

    let start = MapFixture::team_starts()[0];
    let core = Footprint::new(start.research_center_anchor, 4, 4);
    let center = GridPos::new(
        start.research_center_anchor.x + 2,
        start.research_center_anchor.y + 2,
    );
    let expected_boundary = future_wall_perimeter();
    let min_x = expected_boundary.iter().map(|cell| cell.x).min().unwrap();
    let max_x = expected_boundary.iter().map(|cell| cell.x).max().unwrap();
    let min_y = expected_boundary.iter().map(|cell| cell.y).min().unwrap();
    let max_y = expected_boundary.iter().map(|cell| cell.y).max().unwrap();
    assert_eq!((center.x - min_x, max_x - center.x), (50, 49));
    assert_eq!((center.y - min_y, max_y - center.y), (50, 49));
    let expected_gates: HashSet<GridPos> = [
        GridPos::new(center.x, min_y),
        GridPos::new(center.x, max_y),
        GridPos::new(min_x, center.y),
        GridPos::new(max_x, center.y),
    ]
    .into_iter()
    .collect();
    assert_eq!(
        starting_wall_gates().into_iter().collect::<HashSet<_>>(),
        expected_gates,
        "starting_wall_gates must derive the four midpoint Gates"
    );

    // Row-major order over the independent boundary expectation: sorting
    // by (y, x) recreates the seed's walk without reusing its helper.
    let mut expected_row_major: Vec<GridPos> = expected_boundary.iter().copied().collect();
    expected_row_major.sort_by_key(|cell| (cell.y, cell.x));
    assert_eq!(expected_row_major.len(), 396);
    let interior_cells = starting_wall_interior().perimeter_cells();
    assert_eq!(interior_cells.len(), 396);
    assert_eq!(
        interior_cells.iter().copied().collect::<HashSet<_>>(),
        expected_boundary,
        "the interior perimeter must be exactly the authored boundary"
    );
    assert_eq!(
        interior_cells.iter().copied().collect::<HashSet<_>>().len(),
        interior_cells.len(),
        "no boundary cell may repeat"
    );
    for corner in [
        GridPos::new(min_x, min_y),
        GridPos::new(max_x, min_y),
        GridPos::new(min_x, max_y),
        GridPos::new(max_x, max_y),
    ] {
        assert_eq!(
            interior_cells
                .iter()
                .filter(|cell| **cell == corner)
                .count(),
            1,
            "corner {corner:?} must occur exactly once"
        );
    }
    assert_eq!(interior_cells, expected_row_major);

    let index = world.resource::<BuildingIndex>();
    assert_eq!(index.iter().count(), 397);
    assert_eq!(survival_building_count(), 397);
    let core_entity = index.entity(BuildingId(1)).expect("RC keeps ID 1");
    let core_building = world.get::<Building>(core_entity).unwrap();
    assert_eq!(core_building.kind, BuildingKind::ResearchCenter);
    assert_eq!(core_building.team, TeamId(1));
    assert_eq!(*world.get::<Footprint>(core_entity).unwrap(), core);

    let mut walls = 0_usize;
    let mut gates = 0_usize;
    let mut entities = HashSet::new();
    for (offset, cell) in expected_row_major.iter().enumerate() {
        let id = BuildingId(offset as u32 + 2);
        let entity = index
            .entity(id)
            .unwrap_or_else(|| panic!("ring ID {id:?} indexed"));
        assert!(entities.insert(entity), "ring entity for {id:?} repeats");
        let building = world.get::<Building>(entity).unwrap();
        let footprint = *world.get::<Footprint>(entity).unwrap();
        let health = *world.get::<Health>(entity).unwrap();
        let expected_kind = if expected_gates.contains(cell) {
            gates += 1;
            BuildingKind::Gate
        } else {
            walls += 1;
            BuildingKind::Wall
        };
        assert_eq!(building.id, id);
        assert_eq!(building.team, TeamId(1));
        assert_eq!(building.kind, expected_kind, "cell {cell:?}");
        assert!(building.construction.complete, "cell {cell:?} incomplete");
        assert_eq!(footprint, Footprint::new(*cell, 1, 1));
        let spec = building_spec(expected_kind);
        assert_eq!(
            health,
            Health {
                current: spec.max_health,
                max: spec.max_health
            },
            "cell {cell:?} must seed at catalogue HP"
        );
        assert!(!map.is_walkable(*cell), "ring cell {cell:?} unblocked");
    }
    assert_eq!(walls, 392);
    assert_eq!(gates, 4);

    let allocator = world.resource::<IdAllocator>();
    assert_eq!(
        (
            allocator.next_unit,
            allocator.next_building,
            allocator.next_resource
        ),
        (5, 398, 31)
    );

    // No starting spend and the bare seed's state otherwise unchanged.
    let stockpile = world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile;
    assert_eq!(
        stockpile,
        ResourceStockpile {
            food: 200,
            scrap: 300,
            coal: 150,
            crystals: 0,
        }
    );
    assert_eq!(units_of_kind(&world, TeamId(1), UnitKind::Worker), 4);
    let mut workers = world.query::<(&Unit, &Carry, &GatherProgress, &WorkerTask)>();
    assert!(workers.iter(&world).all(|(unit, carry, progress, task)| {
        unit.team == TeamId(1)
            && unit.kind == UnitKind::Worker
            && *carry == Carry::Empty
            && progress.0 == 0.0
            && *task == WorkerTask::Idle
    }));
    assert_eq!(
        *world.resource::<crate::research::ResearchState>(),
        crate::research::ResearchState::default()
    );
    assert_eq!(world.resource::<Underground>(), &Underground::default());
    assert_eq!(crate::production::population_used(&world, TeamId(1)), 4);
    assert_eq!(crate::production::population_cap(&world, TeamId(1)), 10);
    crate::heat::step_heat(&mut world, SIM_STEP_SECONDS);
    let heat = *world.resource::<HeatState>();
    assert_eq!(
        heat.supply,
        building_spec(BuildingKind::ResearchCenter).heat_supply
    );
    assert_eq!(
        heat.demand,
        building_spec(BuildingKind::ResearchCenter).heat_demand
    );
    assert_eq!(crate::heat::surface_efficiency(&world), 1.0);

    // The first paid placement gets ID 398 at the catalogue Wall cost.
    let anchor = GridPos::new(
        start.research_center_anchor.x - 8,
        start.research_center_anchor.y - 8,
    );
    assert!(map.is_walkable(anchor));
    let placed = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Wall,
            anchor,
        },
    );
    assert_eq!(
        placed.reject, None,
        "first paid placement rejected: {placed:?}"
    );
    let paid = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(398))
        .expect("first paid building takes ID 398");
    assert_eq!(
        world.get::<Building>(paid).unwrap().kind,
        BuildingKind::Wall
    );
    assert_eq!(world.resource::<IdAllocator>().next_building, 399);
    let after = world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile;
    assert_eq!(
        after.scrap,
        stockpile.scrap - building_spec(BuildingKind::Wall).cost.scrap
    );
    assert_eq!(after.food, stockpile.food);
    assert_eq!(after.coal, stockpile.coal);
    assert_eq!(after.crystals, stockpile.crystals);
}

/// Gate passage and the seal: Team 1 crosses every Gate both ways between
/// the clear cells on either side; neither team crosses a Wall; Team 2 has
/// no path from any entry to a core approach while the ring is sealed.
#[test]
fn starting_wall_gates_pass_team_one_both_ways_but_seal_team_two_out() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_survival(&mut world, &mut map, &fixture);

    let start = MapFixture::team_starts()[0];
    let center = GridPos::new(
        start.research_center_anchor.x + 2,
        start.research_center_anchor.y + 2,
    );
    for gate in starting_wall_gates() {
        let step = GridPos::new((center.x - gate.x).signum(), (center.y - gate.y).signum());
        let inside = GridPos::new(gate.x + step.x, gate.y + step.y);
        let outside = GridPos::new(gate.x - step.x, gate.y - step.y);
        assert!(
            map.is_walkable(inside),
            "inside cell {inside:?} of gate {gate:?}"
        );
        assert!(
            map.is_walkable(outside),
            "outside cell {outside:?} of gate {gate:?}"
        );
        assert!(!map.is_walkable(gate));
        assert!(map.is_traversable_for(TeamId(1), gate));
        assert!(!map.is_traversable_for(TeamId(2), gate));
        for (from, to) in [(inside, outside), (outside, inside)] {
            let path = map
                .find_path(TeamId(1), from, to)
                .unwrap_or_else(|| panic!("Team 1 cannot cross gate {gate:?} {from:?}->{to:?}"));
            assert!(
                path.contains(&gate),
                "Team 1 route must use gate {gate:?}: {path:?}"
            );
            assert!(
                map.find_path(TeamId(2), from, to).is_none(),
                "Team 2 crossed sealed gate {gate:?} {from:?}->{to:?}"
            );
        }
    }

    let index = world.resource::<BuildingIndex>();
    for (id, entity) in index.iter() {
        let building = world.get::<Building>(*entity).unwrap();
        if building.kind != BuildingKind::Wall {
            continue;
        }
        let cell = world.get::<Footprint>(*entity).unwrap().anchor;
        assert!(
            !map.is_traversable_for(TeamId(1), cell),
            "wall {id:?} at {cell:?} passes Team 1"
        );
        assert!(
            !map.is_traversable_for(TeamId(2), cell),
            "wall {id:?} at {cell:?} passes Team 2"
        );
    }

    let core = Footprint::new(start.research_center_anchor, 4, 4);
    let core_slots = approach_slots(&map, core, &HashSet::new(), usize::MAX);
    assert!(
        !core_slots.is_empty(),
        "the core keeps walkable approach cells"
    );
    for (zone, anchor) in ENTRY_ZONES {
        assert!(
            core_slots
                .iter()
                .all(|slot| map.find_path(TeamId(2), anchor, *slot).is_none()),
            "{zone:?} anchor {anchor:?} reached a core approach through the sealed ring"
        );
    }
}

#[test]
fn survival_seed_creates_one_real_human_core_four_workers_and_economy() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();

    seed_skirmish(&mut world, &mut map, &fixture);

    let economies = &world.resource::<TeamEconomy>().0;
    assert_eq!(economies.len(), 1, "only the human economy is seeded");
    assert_eq!(
        economies[&TeamId(1)].stockpile,
        ResourceStockpile {
            food: 200,
            scrap: 300,
            coal: 150,
            crystals: 0,
        }
    );

    // One completed human Research Center owns a 4×4 Footprint, Dropoff,
    // full catalogue Health, and blocked map cells.
    let mut research_centers = world.query::<(&Building, &Footprint, &Dropoff, &Health)>();
    let research_centers: Vec<_> = research_centers.iter(&world).collect();
    assert_eq!(research_centers.len(), 1);
    for (building, footprint, dropoff, health) in &research_centers {
        assert_eq!(building.kind, BuildingKind::ResearchCenter);
        assert!(building.construction.complete);
        assert_eq!((footprint.width, footprint.height), (4, 4));
        assert_eq!(dropoff.team, building.team);
        let max_health = building_spec(building.kind).max_health;
        assert_eq!(
            **health,
            Health {
                current: max_health,
                max: max_health
            }
        );
        for cell in footprint.cells() {
            assert!(
                !map.is_walkable(cell),
                "Research Center cell {cell:?} unblocked"
            );
        }
    }
    assert_eq!(
        research_centers
            .iter()
            .map(|(b, ..)| b.team)
            .collect::<HashSet<_>>()
            .len(),
        1,
        "the survival fixture seeds one human Research Center"
    );

    // Every Dropoff lives on a real Building entity — no temporary
    // Dropoff-only Research Center exists.
    let mut dropoffs = world.query::<(Entity, &Dropoff)>();
    for (entity, _) in dropoffs.iter(&world) {
        assert!(world.get::<Building>(entity).is_some());
    }

    // Four human workers with fresh worker components, standing on
    // walkable authored cells.
    let mut workers = world.query::<(&Unit, &SimPosition, &Carry, &GatherProgress, &WorkerTask)>();
    let workers: Vec<_> = workers
        .iter(&world)
        .filter(|(unit, ..)| unit.kind == UnitKind::Worker)
        .collect();
    assert_eq!(workers.len(), 4);
    assert!(workers.iter().all(|(unit, ..)| unit.team == TeamId(1)));
    assert!(workers.iter().all(|(_, position, carry, progress, task)| {
        map.is_walkable(map.world_to_cell(position.current))
            && **carry == Carry::Empty
            && progress.0 == 0.0
            && **task == WorkerTask::Idle
    }));

    // Phase B pins the authored census independently of the RESOURCES
    // table: exactly 30 sources carrying IDs 1..=30 — a removed or
    // renumbered row cannot pass by agreeing with itself. The per-source
    // checks below still prove the seed copies the table verbatim.
    assert_eq!(RESOURCES.len(), 30, "Phase B authors 30 sources");
    let expected_ids: HashSet<ResourceId> = (1..=30).map(ResourceId).collect();
    let table_ids: HashSet<ResourceId> = RESOURCES.iter().map(|spawn| spawn.id).collect();
    assert_eq!(
        table_ids, expected_ids,
        "the RESOURCES table carries exactly IDs 1..=30"
    );

    // Every authored finite source: 1×1 blocked footprints, authored
    // amounts and kinds seeded verbatim, registered in the index under
    // exactly the authored ID set.
    let mut sources = world.query::<(&ResourceSource, &Footprint)>();
    let sources: Vec<_> = sources.iter(&world).collect();
    assert_eq!(sources.len(), 30, "the seed spawns every authored source");
    for (source, footprint) in &sources {
        assert_eq!((footprint.width, footprint.height), (1, 1));
        let authored = RESOURCES
            .iter()
            .find(|spawn| spawn.id == source.id)
            .expect("every seeded source resolves to a RESOURCES row");
        assert_eq!(source.kind, authored.kind);
        assert_eq!(
            footprint.anchor, authored.cell,
            "source {:?} seeds at its authored cell",
            source.id
        );
        assert_eq!(
            source.remaining, authored.amount,
            "source {:?} seeds its authored amount",
            source.id
        );
        assert!(
            !map.is_walkable(footprint.anchor),
            "source cell {:?} unblocked",
            footprint.anchor
        );
    }
    let indexed: HashSet<ResourceId> = world
        .resource::<ResourceIndex>()
        .iter()
        .map(|(id, _)| *id)
        .collect();
    assert_eq!(
        indexed, expected_ids,
        "the seeded index registers exactly IDs 1..=30"
    );

    // Indexes and allocator counters sit above the authored maxima
    // (4 units, 1 building, resource IDs 1..=30 → next resource 31).
    assert_eq!(world.resource::<UnitIndex>().iter().count(), 4);
    assert_eq!(world.resource::<BuildingIndex>().iter().count(), 1);
    assert_eq!(*world.resource::<WaveState>(), WaveState::default());
    let allocator = world.resource::<IdAllocator>();
    assert_eq!(
        (
            allocator.next_unit,
            allocator.next_building,
            allocator.next_resource
        ),
        (5, 2, 31)
    );
}

/// The table constructor is normally const-evaluated, so exercise it as
/// runtime code as well: the row carries every authored field verbatim and
/// scales the catalogue base amount by its tier.
#[test]
fn resource_constructor_scales_the_catalogue_amount_by_tier() {
    let cell = GridPos::new(10, 11);
    let spawn = resource(
        std::hint::black_box(77),
        std::hint::black_box(ResourceKind::Scrap),
        std::hint::black_box(cell),
        std::hint::black_box(3),
    );

    assert_eq!(spawn.id, ResourceId(77));
    assert_eq!(spawn.kind, ResourceKind::Scrap);
    assert_eq!(spawn.cell, cell);
    assert_eq!(spawn.amount, resource_amount(ResourceKind::Scrap) * 3);
}

/// The seed's resource allocator derives `next_resource` from the highest
/// ID in the fixture actually being seeded — sparse and empty tables prove
/// it is neither a row count nor a fixed constant.
#[test]
fn seed_resource_allocator_follows_the_highest_fixture_id() {
    // Sparse IDs {3, 42}: next_resource is 43 — max + 1, not len-based.
    let sparse = MapFixture {
        map: GridMap::new(MAP_WIDTH, MAP_HEIGHT),
        resources: vec![
            ResourceSpawn {
                id: ResourceId(3),
                kind: ResourceKind::Food,
                cell: GridPos::new(10, 10),
                amount: 5,
            },
            ResourceSpawn {
                id: ResourceId(42),
                kind: ResourceKind::Scrap,
                cell: GridPos::new(20, 20),
                amount: 7,
            },
        ],
    };
    let mut map = sparse.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &sparse);
    let allocator = world.resource::<IdAllocator>();
    assert_eq!(
        (
            allocator.next_unit,
            allocator.next_building,
            allocator.next_resource
        ),
        (5, 2, 43),
        "sparse fixture: next_resource is the highest seeded ID + 1"
    );
    assert_eq!(world.resource::<ResourceIndex>().iter().count(), 2);

    // Empty table: next_resource starts at 1.
    let empty = MapFixture {
        map: GridMap::new(MAP_WIDTH, MAP_HEIGHT),
        resources: Vec::new(),
    };
    let mut map = empty.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &empty);
    assert_eq!(
        world.resource::<IdAllocator>().next_resource,
        1,
        "empty fixture: next_resource starts at 1"
    );
    // `ResourceIndex` only materializes with the first spawned source.
    assert_eq!(
        world
            .get_resource::<ResourceIndex>()
            .map_or(0, |index| index.iter().count()),
        0,
        "empty fixture seeds no sources"
    );
}

/// `seed_skirmish` installs a fresh empty `Underground` beside the wave,
/// heat and research state — boot, restart, fixture reset and the benchmark
/// all share this one seed path, so every reseed starts at depth zero.
#[test]
fn survival_seed_installs_a_fresh_empty_underground() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();

    seed_skirmish(&mut world, &mut map, &fixture);

    assert_eq!(world.resource::<Underground>(), &Underground::default());
}
