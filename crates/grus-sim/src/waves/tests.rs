use bevy::math::Vec2;
use bevy::prelude::World;

use super::*;
use crate::buildings::ConstructionState;
use crate::catalog::{
    BuildingKind, MAX_LIVE_ALIENS, RESEARCH_TARGET_POINTS, building_spec, unit_spec,
};
use crate::combat::{CombatOrder, CombatTarget, Health, destroy_building, step_combat};
use crate::commands::{UnitIndex, spawn_unit};
use crate::fixture::{
    EntryZone, MAP_HEIGHT, MAP_WIDTH, MapFixture, STARTING_WALL_SIDE_LENGTH, seed_skirmish,
    seed_survival, starting_wall_gates, starting_wall_interior,
};
use crate::ids::{BuildingId, IdAllocator, TeamId, UnitId};
use crate::map::{Footprint, GridMap, GridPos};
use crate::movement::{MoveOrder, SIM_STEP_SECONDS, SimPosition, Unit, step_movement};
use crate::research::ResearchState;
use crate::session::{MatchPhase, MatchSession, resolve_result, set_paused, start_match};
use crate::visibility::{VisibilityMap, refresh_visibility, visible_to};

fn add_team_one_building(
    world: &mut World,
    map: &mut GridMap,
    id: BuildingId,
    kind: BuildingKind,
    anchor: GridPos,
    complete: bool,
) -> bevy::prelude::Entity {
    let spec = building_spec(kind);
    let footprint = Footprint::new(anchor, spec.width, spec.height);
    for cell in footprint.cells() {
        if kind == BuildingKind::Gate {
            assert!(map.set_gate(cell));
        } else {
            assert!(map.set_blocked(cell, true));
        }
    }
    let entity = world
        .spawn((
            Building {
                id,
                team: TeamId(1),
                kind,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete,
                },
            },
            footprint,
            Health {
                current: spec.max_health,
                max: spec.max_health,
            },
        ))
        .id();
    world
        .get_resource_or_insert_with(BuildingIndex::default)
        .insert(id, entity);
    entity
}

fn add_gate_wall_ring(
    world: &mut World,
    map: &mut GridMap,
    footprint: Footprint,
    next_id: &mut u32,
) {
    let gate_cell = footprint.perimeter_cells()[0];
    for cell in footprint.perimeter_cells() {
        let kind = if cell == gate_cell {
            BuildingKind::Gate
        } else {
            BuildingKind::Wall
        };
        add_team_one_building(world, map, BuildingId(*next_id), kind, cell, true);
        *next_id += 1;
    }
}

fn add_alien(world: &mut World, id: UnitId, map: &GridMap, cell: GridPos) -> bevy::prelude::Entity {
    spawn_unit(
        world,
        id,
        TeamId(2),
        map.cell_center(cell),
        UnitKind::Swarmer,
        unit_spec(UnitKind::Swarmer).speed,
    )
}

fn seeded_world() -> (World, GridMap) {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    (world, map)
}

fn unit_cells(world: &World, map: &GridMap) -> std::collections::HashSet<GridPos> {
    world
        .resource::<UnitIndex>()
        .iter()
        .filter_map(|(_, entity)| {
            world
                .get::<SimPosition>(*entity)
                .map(|position| map.world_to_cell(position.current))
        })
        .collect()
}

fn add_team_two_aliens(world: &mut World, map: &GridMap, count: usize) -> Vec<UnitId> {
    let mut occupied = unit_cells(world, map);
    let mut spawned = Vec::with_capacity(count);
    for y in 0..map.height() {
        for x in 0..map.width() {
            let cell = GridPos::new(x, y);
            if !map.is_walkable(cell) || !occupied.insert(cell) {
                continue;
            }
            let id = world.resource_mut::<IdAllocator>().allocate_unit();
            let entity = crate::commands::spawn_unit(
                world,
                id,
                TeamId(2),
                map.cell_center(cell),
                UnitKind::Swarmer,
                unit_spec(UnitKind::Swarmer).speed,
            );
            world.entity_mut(entity).insert(CombatOrder::Attack {
                target: CombatTarget::Building(BuildingId(1)),
                last_target_cell: None,
            });
            spawned.push(id);
            if spawned.len() == count {
                return spawned;
            }
        }
    }
    panic!("fixture has enough walkable cells for the live-alien cap test");
}

#[test]
fn seeded_wave_spawns_distinct_aliens_and_dispatches_attack_moves_in_the_launch_tick() {
    let (mut world, mut map) = seeded_world();
    let occupied_before = unit_cells(&world, &map);
    world.insert_resource(WaveState {
        elapsed: 299.95,
        next_wave: 1,
    });

    step_waves(&mut world, &mut map, 0.05);

    let ids = live_alien_ids(&world, TeamId(2));
    assert_eq!(world.resource::<WaveState>().next_wave, 2);
    assert_eq!(ids.len(), 10);
    let mut spawned_cells = std::collections::HashSet::new();
    for id in ids {
        let entity = world.resource::<UnitIndex>().entity(id).unwrap();
        let cell = map.world_to_cell(world.get::<SimPosition>(entity).unwrap().current);
        assert!(!occupied_before.contains(&cell));
        assert!(
            spawned_cells.insert(cell),
            "wave spawn cells must be unique"
        );
        assert!(matches!(
            world.get::<CombatOrder>(entity),
            Some(CombatOrder::AttackMove { target: None, .. })
        ));
        assert!(world.get::<MoveOrder>(entity).is_some());
    }

    // Wave 1's only zone is North: at least one spawn must land on the
    // anchor's immediate approach ring — the same near-anchor assertion the
    // boosted multi-zone launches already make, so a wrong North spawn
    // location cannot pass.
    let north = EntryZone::North.anchor();
    assert!(
        spawned_cells
            .iter()
            .any(|cell| (cell.x - north.x).abs() <= 2 && (cell.y - north.y).abs() <= 2),
        "no wave-1 alien spawned near the North anchor at {north:?}: {spawned_cells:?}"
    );
}

#[test]
fn wave_spawn_slides_off_a_blocked_entry_anchor_to_the_nearest_free_cell() {
    let (mut world, mut map) = seeded_world();
    // A building placed over the North anchor — wave 1's only zone — must
    // not swallow the spawn: the anchor is offered first by
    // destination_slots, so a walkability gap there would drop the alien
    // inside the footprint where no route can ever start. The 3×3 rect
    // keeps fixed offsets from the derived zone anchor.
    let north = EntryZone::North.anchor();
    map.set_blocked_rect(
        GridPos::new(north.x - 1, north.y),
        GridPos::new(north.x + 1, north.y + 2),
    );
    assert!(!map.is_walkable(north));
    world.insert_resource(WaveState {
        elapsed: 299.95,
        next_wave: 1,
    });

    step_waves(&mut world, &mut map, 0.05);

    let ids = live_alien_ids(&world, TeamId(2));
    assert_eq!(ids.len(), 10);
    for id in ids {
        let entity = world.resource::<UnitIndex>().entity(id).unwrap();
        let cell = map.world_to_cell(world.get::<SimPosition>(entity).unwrap().current);
        assert!(map.is_walkable(cell), "alien spawned on blocked {cell:?}");
        assert!(world.get::<MoveOrder>(entity).is_some());
        assert!(matches!(
            world.get::<CombatOrder>(entity),
            Some(CombatOrder::AttackMove { target: None, .. })
        ));
    }
}

#[test]
fn rejected_wave_routes_retry_once_per_second_after_the_path_opens() {
    let (mut world, mut map) = seeded_world();
    for x in 0..map.width() {
        map.set_blocked(GridPos::new(x, 40), true);
    }
    world.insert_resource(WaveState {
        elapsed: 299.95,
        next_wave: 1,
    });

    step_waves(&mut world, &mut map, 0.05);
    let ids = live_alien_ids(&world, TeamId(2));
    assert_eq!(ids.len(), 10);
    assert!(ids.iter().all(|id| {
        let entity = world.resource::<UnitIndex>().entity(*id).unwrap();
        world.get::<CombatOrder>(entity).is_none() && world.get::<MoveOrder>(entity).is_none()
    }));
    let rejected_route_calls = map.path_call_count();
    assert!(rejected_route_calls > 0);

    for x in 0..map.width() {
        map.set_blocked(GridPos::new(x, 40), false);
    }
    for _ in 0..19 {
        step_waves(&mut world, &mut map, 0.05);
    }
    assert_eq!(map.path_call_count(), rejected_route_calls);
    assert!(ids.iter().all(|id| {
        let entity = world.resource::<UnitIndex>().entity(*id).unwrap();
        world.get::<MoveOrder>(entity).is_none()
    }));

    step_waves(&mut world, &mut map, 0.05);
    assert!(map.path_call_count() > rejected_route_calls);
    let failed: Vec<_> = ids
        .iter()
        .filter(|id| {
            let entity = world.resource::<UnitIndex>().entity(**id).unwrap();
            world.get::<MoveOrder>(entity).is_none()
        })
        .collect();
    assert!(failed.is_empty(), "recovery rejected for {failed:?}");
}

#[test]
fn stranded_and_lost_attack_moves_recover_without_resetting_moving_or_engaged_aliens() {
    let (mut world, mut map) = seeded_world();
    world.insert_resource(WaveState {
        elapsed: 299.95,
        next_wave: 1,
    });
    step_waves(&mut world, &mut map, 0.05);
    let ids = live_alien_ids(&world, TeamId(2));

    let stranded = world.resource::<UnitIndex>().entity(ids[0]).unwrap();
    world.entity_mut(stranded).remove::<MoveOrder>();
    world.get_mut::<SimPosition>(stranded).unwrap().current = Vec2::new(20.5, 20.5);

    let lost_route = world.resource::<UnitIndex>().entity(ids[1]).unwrap();
    world.entity_mut(lost_route).remove::<MoveOrder>();
    world.entity_mut(lost_route).remove::<CombatOrder>();
    world.get_mut::<SimPosition>(lost_route).unwrap().current = Vec2::new(22.5, 20.5);

    let moving = world.resource::<UnitIndex>().entity(ids[2]).unwrap();
    world.get_mut::<SimPosition>(moving).unwrap().current = Vec2::new(24.5, 20.5);

    let engaged = world.resource::<UnitIndex>().entity(ids[3]).unwrap();
    world.entity_mut(engaged).remove::<MoveOrder>();
    world.entity_mut(engaged).insert(CombatOrder::AttackMove {
        destination: GridPos::new(20, 20),
        target: Some(CombatTarget::Building(BuildingId(1))),
        last_target_cell: None,
    });
    world.get_mut::<SimPosition>(engaged).unwrap().current = Vec2::new(26.5, 20.5);

    let in_range = world.resource::<UnitIndex>().entity(ids[4]).unwrap();
    world.entity_mut(in_range).remove::<MoveOrder>();
    world.entity_mut(in_range).insert(CombatOrder::AttackMove {
        destination: GridPos::new(20, 20),
        target: None,
        last_target_cell: None,
    });
    // In attack-move range of the authored Research Center standoff:
    // the RC anchors at (62,46), so cell (54,48) sits on its approach ring.
    let rc_anchor = MapFixture::team_starts()[0].research_center_anchor;
    world.get_mut::<SimPosition>(in_range).unwrap().current =
        map.cell_center(GridPos::new(rc_anchor.x - 8, rc_anchor.y + 2));

    world.insert_resource(WaveState {
        elapsed: 300.95,
        next_wave: 2,
    });
    step_waves(&mut world, &mut map, 0.05);

    assert!(world.get::<MoveOrder>(stranded).is_some());
    assert!(world.get::<MoveOrder>(lost_route).is_some());
    assert!(world.get::<MoveOrder>(moving).is_some());
    assert!(world.get::<MoveOrder>(engaged).is_none());
    assert!(world.get::<MoveOrder>(in_range).is_none());
}

#[test]
fn live_cap_overflow_buffs_only_fresh_wave_units_and_full_cap_launches_nothing() {
    let (mut world, mut map) = seeded_world();
    let existing = add_team_two_aliens(&mut world, &map, MAX_LIVE_ALIENS as usize - 1);
    let prior_health = world
        .get::<Health>(world.resource::<UnitIndex>().entity(existing[0]).unwrap())
        .copied()
        .unwrap();
    world.insert_resource(WaveState {
        elapsed: 1200.0,
        next_wave: 10,
    });

    step_waves(&mut world, &mut map, 0.05);

    let ids = live_alien_ids(&world, TeamId(2));
    assert_eq!(ids.len(), MAX_LIVE_ALIENS as usize);
    let fresh_id = *ids.last().unwrap();
    assert!(!existing.contains(&fresh_id));
    let fresh = world.resource::<UnitIndex>().entity(fresh_id).unwrap();
    assert_eq!(world.get::<Unit>(fresh).unwrap().kind, UnitKind::Behemoth);
    assert_eq!(world.get::<Health>(fresh).unwrap().max, 2400);
    assert_eq!(world.get::<Health>(fresh).unwrap().current, 2400);
    assert_eq!(
        world.get::<Health>(world.resource::<UnitIndex>().entity(existing[0]).unwrap()),
        Some(&prior_health)
    );

    let (mut full_world, mut full_map) = seeded_world();
    let full = add_team_two_aliens(&mut full_world, &full_map, MAX_LIVE_ALIENS as usize);
    let next_unit = full_world.resource::<IdAllocator>().next_unit;
    let full_prior_health = full_world
        .get::<Health>(full_world.resource::<UnitIndex>().entity(full[0]).unwrap())
        .copied()
        .unwrap();
    full_world.insert_resource(WaveState {
        elapsed: 1200.0,
        next_wave: 10,
    });

    step_waves(&mut full_world, &mut full_map, 0.05);

    assert_eq!(
        live_alien_ids(&full_world, TeamId(2)).len(),
        MAX_LIVE_ALIENS as usize
    );
    assert_eq!(full_world.resource::<IdAllocator>().next_unit, next_unit);
    assert_eq!(full_world.resource::<WaveState>().next_wave, 11);
    assert_eq!(
        full_world.get::<Health>(full_world.resource::<UnitIndex>().entity(full[0]).unwrap()),
        Some(&full_prior_health)
    );
}

#[test]
fn integer_wave_budgets_and_ordered_rosters_are_pinned() {
    assert_eq!(wave_budget(1), 10);
    assert_eq!(wave_budget(4), 19);
    assert_eq!(wave_budget(8), 36);
    assert_eq!(wave_budget(10), 48);

    let wave1 = plan_roster(1, wave_budget(1));
    assert_eq!(wave1.swarmers, 10);
    assert_eq!(wave1.total_threat(), 10);

    let wave4 = plan_roster(4, wave_budget(4));
    assert_eq!(
        (
            wave4.behemoths,
            wave4.brutes,
            wave4.spitters,
            wave4.swarmers
        ),
        (0, 0, 3, 10)
    );
    assert_eq!(wave4.total_threat(), 19);

    let wave8 = plan_roster(8, wave_budget(8));
    assert_eq!(
        (
            wave8.behemoths,
            wave8.brutes,
            wave8.spitters,
            wave8.swarmers
        ),
        (0, 2, 2, 18)
    );
    assert_eq!(wave8.total_threat(), 36);

    let wave10 = plan_roster(10, wave_budget(10));
    assert_eq!(
        (
            wave10.behemoths,
            wave10.brutes,
            wave10.spitters,
            wave10.swarmers
        ),
        (1, 0, 1, 5)
    );
    assert_eq!(wave10.total_threat(), 48);
    assert_eq!(
        wave10.ordered_prefix(7),
        [
            UnitKind::Behemoth,
            UnitKind::Spitter,
            UnitKind::Swarmer,
            UnitKind::Swarmer,
            UnitKind::Swarmer,
            UnitKind::Swarmer,
            UnitKind::Swarmer,
        ]
    );

    let capped_wave = plan_roster(100, wave_budget(100)).ordered_prefix(MAX_LIVE_ALIENS as usize);
    assert_eq!(capped_wave.len(), MAX_LIVE_ALIENS as usize);
    assert_eq!(capped_wave[0], UnitKind::Behemoth);
    assert!(
        capped_wave[1..=120]
            .iter()
            .all(|kind| *kind == UnitKind::Brute)
    );
    assert!(
        capped_wave[121..]
            .iter()
            .all(|kind| *kind == UnitKind::Spitter)
    );
}

#[test]
fn roster_unlocks_and_budget_overflow_are_deterministic() {
    let wave1 = plan_roster(1, wave_budget(1));
    assert_eq!((wave1.brutes, wave1.spitters, wave1.behemoths), (0, 0, 0));

    let wave4 = plan_roster(4, wave_budget(4));
    assert_eq!((wave4.brutes, wave4.behemoths), (0, 0));
    assert!(wave4.spitters > 0);

    let wave8 = plan_roster(8, wave_budget(8));
    assert!(wave8.brutes > 0);
    assert_eq!(wave8.behemoths, 0);

    assert_eq!(wave_budget(u64::MAX), u64::MAX);
    let overflow_roster = plan_roster(u64::MAX, wave_budget(u64::MAX));
    assert_eq!(overflow_roster.total_threat(), u64::MAX);
    let capped_prefix = overflow_roster.ordered_prefix(usize::MAX);
    assert_eq!(capped_prefix.len(), MAX_LIVE_ALIENS as usize);
    assert!(capped_prefix.iter().all(|kind| *kind == UnitKind::Brute));
}

// ---- 75% research wave-budget escalation -------------------------------

/// The boosted figure floor(base × 3 / 2), written with the catalogue's
/// widened numerator/denominator arithmetic — the same shape
/// `effective_wave_budget` uses, so tests never hard-code a second
/// rounding rule.
fn boosted_budget(wave: u64) -> u64 {
    u64::try_from(
        u128::from(wave_budget(wave)) * u128::from(RESEARCH_WAVE_BOOST_NUMERATOR)
            / u128::from(RESEARCH_WAVE_BOOST_DENOMINATOR),
    )
    .unwrap_or(u64::MAX)
}

/// The launch budget reads live research against the catalogue-derived
/// wave-boost mark: a missing `ResearchState` and any total strictly
/// below spend `wave_budget(wave)` unchanged; exactly at the threshold —
/// and anywhere above — spends floor(base × 3 / 2).
#[test]
fn launch_budget_flips_exactly_at_75_percent_research() {
    let threshold = unlock_points(RESEARCH_WAVE_BOOST_PERCENT);
    assert_eq!(
        threshold,
        RESEARCH_TARGET_POINTS * RESEARCH_WAVE_BOOST_PERCENT / 100
    );

    // The neutral missing-resource read is zero — never boosted.
    let mut world = World::new();
    assert_eq!(effective_wave_budget(&world, 1), wave_budget(1));

    world.insert_resource(ResearchState {
        points: f64::from(threshold) - 0.5,
    });
    assert_eq!(effective_wave_budget(&world, 1), wave_budget(1));
    assert_eq!(effective_wave_budget(&world, 10), wave_budget(10));

    world.resource_mut::<ResearchState>().points = f64::from(threshold);
    // floor(10 × 1.5) = 15; floor(23 × 1.5) = 34 — integer truncation
    // drops the odd budget's half point; floor(48 × 1.5) = 72.
    assert_eq!(effective_wave_budget(&world, 1), 15);
    assert_eq!(effective_wave_budget(&world, 5), 34);
    assert_eq!(effective_wave_budget(&world, 10), 72);

    world.resource_mut::<ResearchState>().points = f64::from(threshold) + 250.5;
    assert_eq!(effective_wave_budget(&world, 1), 15);
}

/// A launch committed before the crossing keeps the plain roster; the
/// FIRST launch after research reaches 75% spends the boosted budget —
/// wave 1 just under the mark buys 10 swarmers, wave 2 at the mark buys 18.
#[test]
fn first_launch_after_crossing_75_percent_uses_the_boosted_budget() {
    let (mut world, mut map) = seeded_world();

    world.resource_mut::<ResearchState>().points =
        f64::from(unlock_points(RESEARCH_WAVE_BOOST_PERCENT)) - 0.5;
    launch_wave(&mut world, &mut map, 1);
    assert_eq!(
        live_alien_ids(&world, TeamId(2)).len() as u64,
        plan_roster(1, wave_budget(1)).total_units()
    );

    world.resource_mut::<ResearchState>().points =
        f64::from(unlock_points(RESEARCH_WAVE_BOOST_PERCENT));
    launch_wave(&mut world, &mut map, 2);
    assert_eq!(
        live_alien_ids(&world, TeamId(2)).len() as u64,
        plan_roster(1, wave_budget(1)).total_units()
            + plan_roster(2, boosted_budget(2)).total_units()
    );
}

/// The multiplier is selected fresh at every launch, never compounded:
/// three consecutive waves launched while research holds above 75% each
/// spend exactly floor(base × 3 / 2) — the later boosted launches do not
/// see ×2.25.
#[test]
fn repeated_boosted_launches_never_stack_the_multiplier() {
    let (mut world, mut map) = seeded_world();
    world.resource_mut::<ResearchState>().points =
        f64::from(unlock_points(RESEARCH_WAVE_BOOST_PERCENT)) + 90.0;

    let mut spawned = 0_u64;
    for wave in 1..=3_u64 {
        launch_wave(&mut world, &mut map, wave);
        let live = live_alien_ids(&world, TeamId(2)).len() as u64;
        assert_eq!(
            live - spawned,
            plan_roster(wave, boosted_budget(wave)).total_units(),
            "wave {wave} must spend exactly its own 1.5x budget"
        );
        spawned = live;
    }
}

/// A wave committed before the crossing is never re-rolled: after
/// research crosses 75% and a boosted wave lands, the earlier swarmers
/// keep the exact kinds and health they launched with.
#[test]
fn crossing_75_percent_does_not_rebuff_an_already_launched_wave() {
    let (mut world, mut map) = seeded_world();
    launch_wave(&mut world, &mut map, 1);
    let wave_one = live_alien_ids(&world, TeamId(2));
    let committed: Vec<(UnitKind, Health)> = wave_one
        .iter()
        .map(|id| {
            let entity = world.resource::<UnitIndex>().entity(*id).unwrap();
            (
                world.get::<Unit>(entity).unwrap().kind,
                *world.get::<Health>(entity).unwrap(),
            )
        })
        .collect();

    world.resource_mut::<ResearchState>().points =
        f64::from(unlock_points(RESEARCH_WAVE_BOOST_PERCENT));
    launch_wave(&mut world, &mut map, 2);

    assert_eq!(
        live_alien_ids(&world, TeamId(2)).len() as u64,
        wave_one.len() as u64 + plan_roster(2, boosted_budget(2)).total_units()
    );
    for (id, (kind, health)) in wave_one.iter().zip(committed) {
        let entity = world.resource::<UnitIndex>().entity(*id).unwrap();
        assert_eq!(world.get::<Unit>(entity).unwrap().kind, kind);
        assert_eq!(
            world.get::<Health>(entity).unwrap(),
            &health,
            "the already-launched wave keeps its committed health"
        );
    }
}

/// Boosted budgets feed the unchanged zone rotation: wave 10's two-zone
/// launch buys the full 21-unit roster from floor(48 × 1.5) = 72 and
/// wave 30's three-zone launch buys 205 units from floor(248 × 1.5) =
/// 372 — over the 150 cap, so the cap and overflow-health rules consume
/// the boosted roster exactly like a normal one.
#[test]
fn boosted_budgets_apply_to_two_and_three_zone_waves() {
    let (mut world, mut map) = seeded_world();
    world.resource_mut::<ResearchState>().points =
        f64::from(unlock_points(RESEARCH_WAVE_BOOST_PERCENT));

    launch_wave(&mut world, &mut map, 10);
    assert_eq!(plan_roster(10, boosted_budget(10)).total_units(), 21);
    assert_eq!(live_alien_ids(&world, TeamId(2)).len(), 21);
    // The two-zone launch splits the boosted roster across both anchors.
    let cells = unit_cells(&world, &map);
    for zone in zones_for(10) {
        let anchor = zone.anchor();
        assert!(
            cells
                .iter()
                .any(|cell| (cell.x - anchor.x).abs() <= 2 && (cell.y - anchor.y).abs() <= 2),
            "no alien spawned near the {zone:?} anchor at {anchor:?}"
        );
    }

    let (mut world, mut map) = seeded_world();
    world.resource_mut::<ResearchState>().points =
        f64::from(unlock_points(RESEARCH_WAVE_BOOST_PERCENT));
    launch_wave(&mut world, &mut map, 30);
    let wave_thirty = live_alien_ids(&world, TeamId(2));
    assert_eq!(plan_roster(30, boosted_budget(30)).total_units(), 205);
    assert_eq!(wave_thirty.len(), MAX_LIVE_ALIENS as usize);
    let cells = unit_cells(&world, &map);
    for zone in zones_for(30) {
        let anchor = zone.anchor();
        assert!(
            cells
                .iter()
                .any(|cell| (cell.x - anchor.x).abs() <= 2 && (cell.y - anchor.y).abs() <= 2),
            "no alien spawned near the {zone:?} anchor at {anchor:?}"
        );
    }
    // The 55 unspawned threat points fold into health: every capped
    // spawn is buffed above its catalogue base.
    for id in &wave_thirty {
        let entity = world.resource::<UnitIndex>().entity(*id).unwrap();
        let kind = world.get::<Unit>(entity).unwrap().kind;
        let health = world.get::<Health>(entity).unwrap();
        assert!(
            health.max > unit_spec(kind).max_health,
            "{kind:?} must carry overflow health, got {}",
            health.max
        );
        assert_eq!(health.current, health.max);
    }
}

/// The live-alien cap consumes the boosted roster unchanged: with one
/// slot free, boosted wave 10 still spawns only the priority-head
/// Behemoth, folding the larger overflow — floor(48 × 1.5) = 72 budget,
/// 32 unspawned threat — into 3,600 health where the unboosted launch
/// grants 2,400.
#[test]
fn boosted_wave_overflow_buffs_the_capped_spawn_harder() {
    let (mut world, mut map) = seeded_world();
    add_team_two_aliens(&mut world, &map, MAX_LIVE_ALIENS as usize - 1);
    world.resource_mut::<ResearchState>().points =
        f64::from(unlock_points(RESEARCH_WAVE_BOOST_PERCENT));

    launch_wave(&mut world, &mut map, 10);

    let ids = live_alien_ids(&world, TeamId(2));
    assert_eq!(ids.len(), MAX_LIVE_ALIENS as usize);
    let fresh = world
        .resource::<UnitIndex>()
        .entity(*ids.last().unwrap())
        .unwrap();
    assert_eq!(world.get::<Unit>(fresh).unwrap().kind, UnitKind::Behemoth);
    assert_eq!(world.get::<Health>(fresh).unwrap().max, 3_600);
    assert_eq!(world.get::<Health>(fresh).unwrap().current, 3_600);
}

/// `u64::MAX`-class budgets never wrap: the widened boost saturates, the
/// roster builder's arithmetic saturates, and a real launch at the
/// saturated budget still lands inside the 150-alien cap.
#[test]
fn extreme_boosted_budgets_saturate_instead_of_wrapping() {
    let mut world = World::new();
    world.insert_resource(ResearchState {
        points: f64::from(unlock_points(RESEARCH_WAVE_BOOST_PERCENT)),
    });
    // floor(u64::MAX × 3 / 2) exceeds u64 — saturates, never wraps to 0.
    assert_eq!(effective_wave_budget(&world, u64::MAX), u64::MAX);

    let roster = plan_roster(u64::MAX, u64::MAX);
    assert_eq!(roster.total_threat(), u64::MAX);
    assert_eq!(
        roster.ordered_prefix(usize::MAX).len(),
        MAX_LIVE_ALIENS as usize
    );

    let (mut world, mut map) = seeded_world();
    world.resource_mut::<ResearchState>().points =
        f64::from(unlock_points(RESEARCH_WAVE_BOOST_PERCENT));
    launch_wave(&mut world, &mut map, u64::MAX);
    assert_eq!(
        live_alien_ids(&world, TeamId(2)).len(),
        MAX_LIVE_ALIENS as usize
    );
}

// ---- next-wave preview -------------------------------------------------

type Composition = Vec<(UnitKind, usize)>;

/// Previews the wave, lets the real clock launch it, and returns the preview
/// beside the fresh aliens counted by kind, weakest first.
fn preview_and_launch(
    world: &mut World,
    map: &mut GridMap,
    wave: u64,
) -> (Composition, Composition) {
    world.insert_resource(WaveState {
        elapsed: wave_deadline(wave) - f64::from(SIM_STEP_SECONDS),
        next_wave: wave,
    });
    let before = live_alien_ids(world, TeamId(2));
    let preview = next_wave_roster(world);

    step_waves(world, map, SIM_STEP_SECONDS);

    let fresh: Vec<UnitKind> = live_alien_ids(world, TeamId(2))
        .into_iter()
        .filter(|id| !before.contains(id))
        .map(|id| {
            let entity = world.resource::<UnitIndex>().entity(id).unwrap();
            world.get::<Unit>(entity).unwrap().kind
        })
        .collect();
    let launched = [
        UnitKind::Swarmer,
        UnitKind::Spitter,
        UnitKind::Brute,
        UnitKind::Behemoth,
    ]
    .into_iter()
    .map(|kind| (kind, fresh.iter().filter(|other| **other == kind).count()))
    .filter(|(_, count)| *count > 0)
    .collect();
    (preview, launched)
}

#[test]
fn next_wave_preview_equals_the_launched_wave_plain_boosted_and_capped() {
    let boost = f64::from(unlock_points(RESEARCH_WAVE_BOOST_PERCENT));
    let cap = MAX_LIVE_ALIENS as usize;
    // (wave, research points, aliens already alive, expected spawn count)
    for (wave, points, alive, spawned) in [
        (1, 0.0, 0, 10),
        (10, 0.0, 0, plan_roster(10, wave_budget(10)).total_units()),
        (10, boost, 0, 21),
        (30, boost, 0, MAX_LIVE_ALIENS.into()),
        (30, 0.0, cap - 20, 20),
    ] {
        let (mut world, mut map) = seeded_world();
        world.resource_mut::<ResearchState>().points = points;
        if alive > 0 {
            add_team_two_aliens(&mut world, &map, alive);
        }

        let (preview, launched) = preview_and_launch(&mut world, &mut map, wave);

        assert_eq!(preview, launched, "wave {wave}, {points} rp, {alive} alive");
        assert_eq!(
            preview.iter().map(|(_, count)| *count as u64).sum::<u64>(),
            spawned,
            "wave {wave}, {points} rp, {alive} alive"
        );
    }
}

#[test]
fn next_wave_preview_is_empty_without_a_clock_or_room_under_the_cap() {
    let (mut world, map) = seeded_world();
    world.remove_resource::<WaveState>();
    assert!(next_wave_roster(&world).is_empty());

    world.insert_resource(WaveState::default());
    assert_eq!(next_wave_roster(&world), [(UnitKind::Swarmer, 10)]);

    add_team_two_aliens(&mut world, &map, MAX_LIVE_ALIENS as usize);
    assert!(next_wave_roster(&world).is_empty());
}

#[test]
fn zones_rotate_at_the_two_and_three_zone_breakpoints() {
    assert_eq!(zones_for(9), [EntryZone::North]);
    assert_eq!(zones_for(10), [EntryZone::East, EntryZone::South]);
    assert_eq!(zones_for(19), [EntryZone::South, EntryZone::West]);
    assert_eq!(
        zones_for(20),
        [EntryZone::West, EntryZone::North, EntryZone::East]
    );
}

#[test]
fn timer_warning_and_launch_edges_are_derived_and_exactly_once() {
    let world = World::new();
    let mut state = WaveState::default();

    assert_eq!(state.advance(&world, 269.0), 1..1);
    assert_eq!(state.remaining_seconds(), 31.0);
    assert_eq!(state.incoming_zones(), None);

    assert_eq!(state.advance(&world, 1.0), 1..1);
    assert_eq!(state.remaining_seconds(), 30.0);
    assert_eq!(state.incoming_zones(), Some(vec![EntryZone::North]));

    assert_eq!(state.advance(&world, 30.0), 1..2);
    assert_eq!(state.next_wave, 2);
    assert_eq!(state.remaining_seconds(), 100.0);
    assert_eq!(state.incoming_zones(), None);
    assert_eq!(state.advance(&world, 0.05), 2..2);

    assert_eq!(state.advance(&world, 200.0), 2..4);
    assert_eq!(state.next_wave, 4);
    assert_eq!(state.advance(&world, 0.0), 4..4);
}

#[test]
fn timer_freezes_outside_playing_and_uses_the_session_free_playing_convention() {
    let mut world = World::new();
    world.insert_resource(MatchSession {
        phase: MatchPhase::Start,
    });
    let mut state = WaveState::default();
    assert_eq!(state.advance(&world, 100.0), 1..1);
    assert_eq!(state.elapsed, 0.0);

    start_match(&mut world);
    assert_eq!(state.advance(&world, 100.0), 1..1);
    assert_eq!(state.elapsed, 100.0);

    set_paused(&mut world, true);
    assert_eq!(state.advance(&world, 100.0), 1..1);
    assert_eq!(state.elapsed, 100.0);
    set_paused(&mut world, false);
    assert_eq!(state.advance(&world, 200.0), 1..2);

    resolve_result(&mut world, TeamId(1));
    assert_eq!(state.advance(&world, 100.0), 2..2);
    assert_eq!(state.elapsed, 300.0);

    let mut session_free = WaveState::default();
    assert_eq!(session_free.advance(&World::new(), 300.0), 1..2);
}

#[test]
fn timer_rejects_non_finite_or_negative_deltas_without_rewinding() {
    let world = World::new();
    let mut state = WaveState::default();
    state.advance(&world, 12.0);
    assert_eq!(state.advance(&world, -5.0), 1..1);
    assert_eq!(state.advance(&world, f32::NAN), 1..1);
    assert_eq!(state.elapsed, 12.0);
}

#[test]
fn a_pathological_delta_launches_at_most_the_catch_up_limit() {
    let world = World::new();
    let mut state = WaveState::default();

    // A set_sim_speed-scale spike owes ~5e8 waves; the per-tick limit bounds
    // the work and the clock clamp absorbs the skipped backlog.
    let due = state.advance(&world, 1.0e12);
    assert_eq!(due, 1..(WAVE_CATCH_UP_LIMIT + 1));
    assert_eq!(state.next_wave, WAVE_CATCH_UP_LIMIT + 1);
    assert_eq!(state.remaining_seconds(), 0.0);

    // Cadence resumes immediately and one-at-a-time from the first
    // unlaunched deadline — no perpetual maximum-rate spew.
    assert_eq!(
        state.advance(&world, 0.05),
        (WAVE_CATCH_UP_LIMIT + 1)..(WAVE_CATCH_UP_LIMIT + 2)
    );
    assert_eq!(
        state.advance(&world, 0.05),
        (WAVE_CATCH_UP_LIMIT + 2)..(WAVE_CATCH_UP_LIMIT + 2)
    );
    let nearly_interval = f64::from(WAVE_INTERVAL_SECONDS) - 0.1;
    assert_eq!(
        state.advance(&world, nearly_interval as f32),
        (WAVE_CATCH_UP_LIMIT + 2)..(WAVE_CATCH_UP_LIMIT + 3)
    );
}

#[test]
fn failed_core_route_uses_nearest_reachable_site_under_real_fog() {
    let mut world = World::new();
    let mut map = GridMap::new(48, 40);
    let alien = add_alien(&mut world, UnitId(1), &map, GridPos::new(4, 20));
    add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::ResearchCenter,
        GridPos::new(30, 18),
        true,
    );
    let unreachable_near_site = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(2),
        BuildingKind::Wall,
        GridPos::new(14, 20),
        true,
    );
    let unreachable_near_footprint = *world.get::<Footprint>(unreachable_near_site).unwrap();
    let reachable_tie_winner = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(3),
        BuildingKind::Wall,
        GridPos::new(4, 33),
        false,
    );
    let reachable_tie_loser = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(4),
        BuildingKind::Wall,
        GridPos::new(4, 7),
        false,
    );
    for y in 0..map.height() {
        map.set_blocked(GridPos::new(13, y), true);
    }

    world.insert_resource(VisibilityMap::default());
    refresh_visibility(&mut world, &map);
    let winner_footprint = *world.get::<Footprint>(reachable_tie_winner).unwrap();
    assert!(
        !visible_to(&world, TeamId(2), winner_footprint),
        "the fallback site must begin outside real alien vision"
    );
    let near_slots = objective_slots(&map, unreachable_near_footprint);
    assert!(!near_slots.is_empty());
    assert!(near_slots.iter().all(|slot| {
        map.find_path(TeamId(2), GridPos::new(4, 20), *slot)
            .is_none()
    }));
    assert!(
        !world
            .get::<Building>(reachable_tie_winner)
            .unwrap()
            .construction
            .complete,
        "unfinished sites participate in structure selection"
    );

    retry_stranded_aliens(&mut world, &mut map);

    let order = world.get::<CombatOrder>(alien).unwrap();
    let CombatOrder::AttackMove {
        destination,
        target,
        ..
    } = order
    else {
        panic!("fallback must install an ordinary AttackMove")
    };
    assert_eq!(*target, None, "fallback never inserts a direct Attack");
    assert!(winner_footprint.is_immediately_adjacent(*destination));
    assert!(world.get::<FailedFallbackRevision>(alien).is_none());
    assert!(world.get::<MoveOrder>(alien).is_some());
    assert!(!visible_to(&world, TeamId(2), winner_footprint));
    assert_eq!(
        world.get::<Building>(unreachable_near_site).unwrap().id,
        BuildingId(2)
    );
    assert!(
        !world
            .get::<Footprint>(reachable_tie_loser)
            .unwrap()
            .is_immediately_adjacent(*destination),
        "equal-distance sites use the lower stable BuildingId"
    );

    for _ in 0..1000 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        refresh_visibility(&mut world, &map);
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
        if matches!(
            world.get::<CombatOrder>(alien),
            Some(CombatOrder::AttackMove {
                target: Some(CombatTarget::Building(BuildingId(3))),
                ..
            })
        ) {
            break;
        }
        assert!(matches!(
            world.get::<CombatOrder>(alien),
            Some(CombatOrder::AttackMove { target: None, .. })
        ));
    }
    assert!(visible_to(&world, TeamId(2), winner_footprint));
    assert!(matches!(
        world.get::<CombatOrder>(alien),
        Some(CombatOrder::AttackMove {
            target: Some(CombatTarget::Building(BuildingId(3))),
            ..
        })
    ));
}

#[test]
fn gate_in_a_full_wall_ring_is_never_an_alien_route_through() {
    let mut world = World::new();
    let mut map = GridMap::new(48, 48);
    let alien = add_alien(&mut world, UnitId(1), &map, GridPos::new(4, 23));
    add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::ResearchCenter,
        GridPos::new(22, 22),
        true,
    );

    let gate_cell = GridPos::new(23, 20);
    let mut next_id = 2;
    let mut ring_walls = Vec::new();
    for y in 20..28 {
        for x in 20..28 {
            if x != 20 && x != 27 && y != 20 && y != 27 {
                continue;
            }
            let cell = GridPos::new(x, y);
            let kind = if cell == gate_cell {
                BuildingKind::Gate
            } else {
                BuildingKind::Wall
            };
            let entity =
                add_team_one_building(&mut world, &mut map, BuildingId(next_id), kind, cell, true);
            if kind == BuildingKind::Wall {
                ring_walls.push(entity);
            }
            next_id += 1;
        }
    }
    assert!(!map.is_walkable(gate_cell));
    assert!(!map.is_traversable_for(TeamId(2), gate_cell));
    assert!(map.is_traversable_for(TeamId(1), gate_cell));
    assert!(
        map.find_path(TeamId(2), GridPos::new(4, 23), GridPos::new(21, 23))
            .is_none(),
        "the wall ring, including its Gate, seals the core route"
    );
    assert!(
        map.find_path(TeamId(1), GridPos::new(4, 23), GridPos::new(21, 23))
            .is_some(),
        "the Gate remains a valid intermediate route for humans"
    );
    assert!(!ring_walls.is_empty());

    retry_stranded_aliens(&mut world, &mut map);

    let CombatOrder::AttackMove {
        destination,
        target: None,
        ..
    } = world.get::<CombatOrder>(alien).unwrap()
    else {
        panic!("a sealed ring still receives a normal AttackMove")
    };
    assert!(
        ring_walls.iter().any(|wall| {
            world
                .get::<Footprint>(*wall)
                .is_some_and(|footprint| footprint.is_immediately_adjacent(*destination))
        }),
        "the chosen objective is a reachable wall on the outside of the ring"
    );
    assert!(world.get::<MoveOrder>(alien).is_some());
}

#[test]
fn retry_preserves_an_accepted_fallback_order_waiting_at_a_hidden_slot() {
    let mut world = World::new();
    let mut map = GridMap::new(48, 48);
    let alien = add_alien(&mut world, UnitId(1), &map, GridPos::new(4, 23));
    // The sealed core sits far away so its standoff footprint cannot cover
    // the forward wall's approach slot through the `in_core_range` skip. The
    // ring is two cells thick: `plan_move_route`'s four-candidate
    // destination scan must stay inside it, or the objective dispatch
    // escapes to an outer cell and the fallback never runs.
    add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::ResearchCenter,
        GridPos::new(38, 38),
        true,
    );
    let mut next_id = 3;
    for y in 35..45 {
        for x in 35..45 {
            if x > 36 && x < 43 && y > 36 && y < 43 {
                continue;
            }
            add_team_one_building(
                &mut world,
                &mut map,
                BuildingId(next_id),
                BuildingKind::Wall,
                GridPos::new(x, y),
                true,
            );
            next_id += 1;
        }
    }
    let forward_wall = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(2),
        BuildingKind::Wall,
        GridPos::new(16, 16),
        true,
    );
    let forward_footprint = *world.get::<Footprint>(forward_wall).unwrap();

    world.insert_resource(VisibilityMap::default());
    refresh_visibility(&mut world, &map);
    assert!(
        !visible_to(&world, TeamId(2), forward_footprint),
        "the fallback structure begins outside real alien vision"
    );

    retry_stranded_aliens(&mut world, &mut map);
    let CombatOrder::AttackMove {
        destination,
        target: None,
        ..
    } = world.get::<CombatOrder>(alien).unwrap()
    else {
        panic!("a sealed core still falls back to a reachable wall")
    };
    let fallback_slot = *destination;
    let objective = world.get::<FallbackObjective>(alien).unwrap().0;
    assert_eq!(objective, BuildingId(2), "the nearest reachable structure");
    assert!(forward_footprint.is_immediately_adjacent(fallback_slot));
    assert!(
        !visible_to(&world, TeamId(2), forward_footprint),
        "marching does not run the end-of-tick reveal"
    );

    // March to the approach slot without combat or visibility steps: the
    // structure stays hidden, so the order sits pre-acquisition exactly as
    // it does on the arrival tick in a live run.
    for _ in 0..2000 {
        if world.get::<MoveOrder>(alien).is_none() {
            break;
        }
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
    }
    assert!(world.get::<MoveOrder>(alien).is_none());
    assert_eq!(
        map.world_to_cell(world.get::<SimPosition>(alien).unwrap().current),
        fallback_slot,
        "the route must finish on the accepted approach slot"
    );
    assert!(!visible_to(&world, TeamId(2), forward_footprint));

    // A retry boundary inside the pre-acquisition window must not replace
    // the order or re-run the objective/fallback probes.
    let order_at_slot = world.get::<CombatOrder>(alien).unwrap().clone();
    let calls_at_slot = map.path_call_count();
    retry_stranded_aliens(&mut world, &mut map);
    retry_stranded_aliens(&mut world, &mut map);
    assert_eq!(map.path_call_count(), calls_at_slot);
    assert_eq!(
        world.get::<CombatOrder>(alien).unwrap(),
        &order_at_slot,
        "a live fallback objective keeps the targetless AttackMove"
    );
    assert_eq!(world.get::<FallbackObjective>(alien).unwrap().0, objective);
    assert!(world.get::<MoveOrder>(alien).is_none());

    // The held order still acquires on the next real fog reveal.
    refresh_visibility(&mut world, &map);
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(matches!(
        world.get::<CombatOrder>(alien),
        Some(CombatOrder::AttackMove {
            target: Some(CombatTarget::Building(id)),
            ..
        }) if *id == objective
    ));

    // A dead recorded structure releases the alien back to ordinary retry:
    // the sealed core stays unreachable, so fallback re-dispatches to the
    // next nearest reachable ring wall and re-records the objective.
    let objective_entity = world.resource::<BuildingIndex>().entity(objective).unwrap();
    destroy_building(&mut world, &mut map, objective_entity);
    world.entity_mut(alien).insert(CombatOrder::AttackMove {
        destination: fallback_slot,
        target: None,
        last_target_cell: None,
    });
    retry_stranded_aliens(&mut world, &mut map);
    let CombatOrder::AttackMove {
        destination: retasked,
        target: None,
        ..
    } = world.get::<CombatOrder>(alien).unwrap()
    else {
        panic!("a dead fallback objective returns the alien to retry")
    };
    let ring_walls: Vec<Footprint> = (3..next_id)
        .filter_map(|id| {
            world
                .resource::<BuildingIndex>()
                .entity(BuildingId(id))
                .and_then(|entity| world.get::<Footprint>(entity).copied())
        })
        .collect();
    assert!(
        ring_walls
            .iter()
            .any(|footprint| footprint.is_immediately_adjacent(*retasked)),
        "the retasked objective is another reachable ring wall"
    );
    assert_ne!(
        world.get::<FallbackObjective>(alien).unwrap().0,
        objective,
        "the retask records the new structure, not the dead one"
    );
}

#[test]
fn retry_retasks_a_fallback_waiter_parked_outside_acquisition_range() {
    let mut world = World::new();
    let mut map = GridMap::new(48, 48);
    let alien = add_alien(&mut world, UnitId(1), &map, GridPos::new(4, 23));
    // Same sealed core as the preservation test: the objective dispatch
    // rejects Unreachable, so the fallback path runs.
    add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::ResearchCenter,
        GridPos::new(38, 38),
        true,
    );
    let mut next_id = 3;
    for y in 35..45 {
        for x in 35..45 {
            if x > 36 && x < 43 && y > 36 && y < 43 {
                continue;
            }
            add_team_one_building(
                &mut world,
                &mut map,
                BuildingId(next_id),
                BuildingKind::Wall,
                GridPos::new(x, y),
                true,
            );
            next_id += 1;
        }
    }
    let forward_wall = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(2),
        BuildingKind::Wall,
        GridPos::new(16, 16),
        true,
    );
    let forward_footprint = *world.get::<Footprint>(forward_wall).unwrap();

    retry_stranded_aliens(&mut world, &mut map);
    assert_eq!(
        world.get::<FallbackObjective>(alien).unwrap().0,
        BuildingId(2)
    );

    // Reservation crowding can push `plan_move_route`'s candidate scan past
    // the perimeter, so the accepted goal lands outside the recorded
    // structure's acquisition reach. Stand the alien on that dead route end
    // exactly as arrival leaves it: no MoveOrder, targetless AttackMove
    // anchored to the accepted cell.
    let parked = GridPos::new(5, 5);
    assert!(map.is_walkable(parked));
    let parked_center = map.cell_center(parked);
    assert!(
        parked_center.distance(forward_footprint.closest_point(parked_center)) > ATTACK_MOVE_RADIUS,
        "the substituted destination must sit outside acquisition reach"
    );
    world.entity_mut(alien).insert(CombatOrder::AttackMove {
        destination: parked,
        target: None,
        last_target_cell: None,
    });
    world.entity_mut(alien).remove::<MoveOrder>();
    world.get_mut::<SimPosition>(alien).unwrap().current = parked_center;

    retry_stranded_aliens(&mut world, &mut map);

    // Out of the recorded structure's reach the parked alien is stranded,
    // not tasked: the retry re-dispatches toward a reachable structure
    // instead of preserving the dead route end.
    let CombatOrder::AttackMove {
        destination,
        target: None,
        ..
    } = world.get::<CombatOrder>(alien).unwrap()
    else {
        panic!("the retasked alien keeps an ordinary AttackMove")
    };
    assert_ne!(*destination, parked);
    assert!(
        forward_footprint.is_immediately_adjacent(*destination),
        "the nearest reachable structure is the forward wall"
    );
}

#[test]
fn launch_rejected_core_attack_moves_fall_back_to_a_reachable_wall() {
    let mut world = World::new();
    world.insert_resource(IdAllocator::new(1, 100, 1));
    let mut map = GridMap::new(MAP_WIDTH, MAP_HEIGHT);
    // The authored human Research Center anchor; the wall ring below keeps
    // fixed offsets from it so the fortress follows the city.
    let core_anchor = MapFixture::team_starts()[0].research_center_anchor;
    add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::ResearchCenter,
        core_anchor,
        true,
    );
    let mut next_id = 2;
    let mut wall_footprints = Vec::new();
    // An 8×8 ring of border cells around the 4×4 core, gate on the north
    // edge — anchor+(-2,-2) through anchor+(5,5) inclusive.
    for dy in -2..6 {
        for dx in -2..6 {
            if dx != -2 && dx != 5 && dy != -2 && dy != 5 {
                continue;
            }
            let cell = GridPos::new(core_anchor.x + dx, core_anchor.y + dy);
            let kind = if cell == GridPos::new(core_anchor.x + 1, core_anchor.y - 2) {
                BuildingKind::Gate
            } else {
                BuildingKind::Wall
            };
            let entity =
                add_team_one_building(&mut world, &mut map, BuildingId(next_id), kind, cell, true);
            wall_footprints.push(*world.get::<Footprint>(entity).unwrap());
            next_id += 1;
        }
    }

    let calls_before_launch = map.path_call_count();
    launch_wave(&mut world, &mut map, 1);

    let aliens = live_alien_ids(&world, TeamId(2));
    assert_eq!(aliens.len(), 10);
    let launch_calls = map.path_call_count() - calls_before_launch;
    assert!(
        launch_calls <= aliens.len() as u64 + 2,
        "the shared component memo leaves only the first failed objective probe plus one fallback route per alien: {launch_calls}"
    );
    let assigned = aliens
        .iter()
        .filter_map(|id| {
            let entity = world.resource::<UnitIndex>().entity(*id)?;
            let order = world.get::<CombatOrder>(entity)?;
            let CombatOrder::AttackMove {
                destination,
                target: None,
                ..
            } = order
            else {
                return None;
            };
            Some((entity, *destination))
        })
        .collect::<Vec<_>>();
    assert!(!assigned.is_empty());
    assert!(
        assigned.iter().all(|(entity, destination)| {
            world.get::<MoveOrder>(*entity).is_some()
                && wall_footprints.iter().any(|footprint| {
                    let point = map.cell_center(*destination);
                    footprint.closest_point(point).distance(point) <= ATTACK_MOVE_RADIUS
                })
        }),
        "assigned={assigned:?}, routes={:?}",
        assigned
            .iter()
            .map(|(entity, _)| world
                .get::<MoveOrder>(*entity)
                .map(|order| (order.goal, order.waypoints.len())))
            .collect::<Vec<_>>()
    );
}

#[test]
fn launch_uses_distance_ranked_fallback_when_core_has_no_approach_slots() {
    let mut world = World::new();
    world.insert_resource(IdAllocator::new(1, 100, 1));
    let mut map = GridMap::new(MAP_WIDTH, MAP_HEIGHT);
    // The authored human Research Center anchor; the far wall keeps a
    // fixed core-relative offset while the near wall keeps its near-entry
    // role off the north zone anchor, preserving the distance ranking.
    let core_anchor = MapFixture::team_starts()[0].research_center_anchor;
    let core = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::ResearchCenter,
        core_anchor,
        true,
    );
    let far_low_id = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(2),
        BuildingKind::Wall,
        GridPos::new(core_anchor.x - 44, core_anchor.y + 24),
        true,
    );
    let north = EntryZone::North.anchor();
    let near_high_id = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(99),
        BuildingKind::Wall,
        GridPos::new(north.x - 2, north.y + 9),
        true,
    );
    let core_footprint = *world.get::<Footprint>(core).unwrap();
    let mut next_id = 100;
    add_gate_wall_ring(&mut world, &mut map, core_footprint, &mut next_id);
    assert!(objective_slots(&map, core_footprint).is_empty());

    launch_wave(&mut world, &mut map, 1);

    let near_footprint = *world.get::<Footprint>(near_high_id).unwrap();
    let far_footprint = *world.get::<Footprint>(far_low_id).unwrap();
    let assignments = live_alien_ids(&world, TeamId(2))
        .into_iter()
        .filter_map(|id| {
            let entity = world.resource::<UnitIndex>().entity(id)?;
            let CombatOrder::AttackMove { destination, .. } = world.get::<CombatOrder>(entity)?
            else {
                return None;
            };
            Some(*destination)
        })
        .collect::<Vec<_>>();
    assert!(!assignments.is_empty());
    assert!(assignments.iter().all(|destination| {
        let point = map.cell_center(*destination);
        near_footprint.closest_point(point).distance_squared(point)
            < far_footprint.closest_point(point).distance_squared(point)
    }));
}

#[test]
fn retry_uses_distance_ranked_fallback_when_core_has_no_approach_slots() {
    let mut world = World::new();
    let mut map = GridMap::new(48, 40);
    let alien = add_alien(&mut world, UnitId(1), &map, GridPos::new(4, 20));
    let core = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::ResearchCenter,
        GridPos::new(30, 18),
        true,
    );
    let far_low_id = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(2),
        BuildingKind::Wall,
        GridPos::new(18, 5),
        true,
    );
    let near_high_id = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(99),
        BuildingKind::Wall,
        GridPos::new(10, 20),
        true,
    );
    let core_footprint = *world.get::<Footprint>(core).unwrap();
    let mut next_id = 100;
    add_gate_wall_ring(&mut world, &mut map, core_footprint, &mut next_id);
    assert!(objective_slots(&map, core_footprint).is_empty());

    retry_stranded_aliens(&mut world, &mut map);

    let near_footprint = *world.get::<Footprint>(near_high_id).unwrap();
    let far_footprint = *world.get::<Footprint>(far_low_id).unwrap();
    let CombatOrder::AttackMove {
        destination,
        target: None,
        ..
    } = world.get::<CombatOrder>(alien).unwrap()
    else {
        panic!("the nearest reachable structure receives a normal AttackMove")
    };
    assert!(near_footprint.is_immediately_adjacent(*destination));
    assert!(!far_footprint.is_immediately_adjacent(*destination));
}

#[test]
fn acquired_core_route_falls_back_after_a_map_change_seals_its_pursuit() {
    let mut world = World::new();
    let mut map = GridMap::new(40, 32);
    let alien = add_alien(&mut world, UnitId(1), &map, GridPos::new(23, 14));
    let core = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::ResearchCenter,
        GridPos::new(30, 14),
        true,
    );
    let core_footprint = *world.get::<Footprint>(core).unwrap();
    let core_slots = alien_objective(&world, &map).unwrap().slots;
    assert!(command_accepted(
        &dispatch_attack_move(&mut world, &mut map, UnitId(1), core_slots[0]),
        UnitId(1)
    ));
    world.insert_resource(VisibilityMap::default());
    refresh_visibility(&mut world, &map);
    assert!(visible_to(&world, TeamId(2), core_footprint));
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(matches!(
        world.get::<CombatOrder>(alien),
        Some(CombatOrder::AttackMove {
            target: Some(CombatTarget::Building(BuildingId(1))),
            ..
        })
    ));
    assert!(world.get::<MoveOrder>(alien).is_some());

    for y in 0..map.height() {
        if y != 14 {
            map.set_blocked(GridPos::new(25, y), true);
        }
    }
    let fallback = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(3),
        BuildingKind::Wall,
        GridPos::new(25, 14),
        true,
    );
    step_movement(&mut world, &map, SIM_STEP_SECONDS);
    assert_eq!(
        world.get::<MoveOrder>(alien).unwrap().last_failed_replan,
        Some(map.revision())
    );

    retry_stranded_aliens(&mut world, &mut map);

    let CombatOrder::AttackMove {
        destination,
        target: None,
        ..
    } = world.get::<CombatOrder>(alien).unwrap()
    else {
        panic!("an acquired but unreachable core pursuit must use fallback")
    };
    assert!(
        world
            .get::<Footprint>(fallback)
            .unwrap()
            .is_immediately_adjacent(*destination)
    );
    assert!(world.get::<MoveOrder>(alien).is_some());
    assert!(
        world
            .get::<MoveOrder>(alien)
            .unwrap()
            .last_failed_replan
            .is_none()
    );
}

#[test]
fn preserved_core_route_falls_back_after_a_wall_closes_its_only_path_and_recovers_after_breach() {
    let mut world = World::new();
    let mut map = GridMap::new(40, 32);
    let alien = add_alien(&mut world, UnitId(1), &map, GridPos::new(4, 16));
    add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::ResearchCenter,
        GridPos::new(30, 14),
        true,
    );
    let far_wall = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(2),
        BuildingKind::Wall,
        GridPos::new(14, 16),
        true,
    );
    let core_slots = alien_objective(&world, &map).unwrap().slots;
    assert!(command_accepted(
        &dispatch_attack_move(&mut world, &mut map, UnitId(1), core_slots[0]),
        UnitId(1)
    ));
    assert!(world.get::<MoveOrder>(alien).is_some());

    // The route crosses this one-cell gap. Building a Wall there invalidates
    // the core order while movement deliberately preserves its failed route.
    for y in 0..map.height() {
        if y != 16 {
            map.set_blocked(GridPos::new(12, y), true);
        }
    }
    let breach_wall = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(3),
        BuildingKind::Wall,
        GridPos::new(12, 16),
        true,
    );
    step_movement(&mut world, &map, SIM_STEP_SECONDS);
    assert_eq!(
        world.get::<MoveOrder>(alien).unwrap().last_failed_replan,
        Some(map.revision())
    );
    let failed_core_goal = world.get::<MoveOrder>(alien).unwrap().goal;

    world.insert_resource(WaveState {
        elapsed: 20.95,
        next_wave: 2,
    });
    step_waves(&mut world, &mut map, 0.05);
    let CombatOrder::AttackMove {
        destination,
        target: None,
        ..
    } = world.get::<CombatOrder>(alien).unwrap()
    else {
        panic!("the failed core route must be replaced with an AttackMove")
    };
    assert!(
        world
            .get::<Footprint>(breach_wall)
            .unwrap()
            .is_immediately_adjacent(*destination)
    );
    assert_ne!(*destination, failed_core_goal);
    assert_eq!(
        world.get::<MoveOrder>(alien).unwrap().last_failed_replan,
        None,
        "the accepted fallback replaces the preserved core route"
    );

    let fallback_slot = *destination;
    world.get_mut::<SimPosition>(alien).unwrap().current = map.cell_center(fallback_slot);
    world.get_mut::<Health>(breach_wall).unwrap().current = 1;
    world.get_mut::<Health>(far_wall).unwrap().current = 1;
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        world
            .resource::<BuildingIndex>()
            .entity(BuildingId(3))
            .is_none()
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(matches!(
        world.get::<CombatOrder>(alien),
        Some(CombatOrder::AttackMove {
            target: Some(CombatTarget::Building(BuildingId(2))),
            ..
        })
    ));
    assert!(
        world
            .resource::<BuildingIndex>()
            .entity(BuildingId(2))
            .is_some()
    );
    assert!(
        map.is_walkable(GridPos::new(12, 16)),
        "destroying the fallback opens the route through the breach"
    );

    // Retain AttackMove's nearby wall chewing. Destroying that second site
    // ends its pursuit leg at the fallback destination, so the ordinary
    // one-second retry can assign the Research Center route again.
    for _ in 0..30 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_combat(&mut world, &mut map, 1.0);
        if world
            .resource::<BuildingIndex>()
            .entity(BuildingId(2))
            .is_none()
            && world.get::<MoveOrder>(alien).is_none()
            && !matches!(
                world.get::<CombatOrder>(alien),
                Some(CombatOrder::AttackMove {
                    target: Some(CombatTarget::Building(BuildingId(2))),
                    ..
                })
            )
        {
            break;
        }
    }
    assert!(
        world
            .resource::<BuildingIndex>()
            .entity(BuildingId(2))
            .is_none()
    );
    world.insert_resource(WaveState {
        elapsed: 21.95,
        next_wave: 2,
    });
    step_waves(&mut world, &mut map, 0.05);
    assert!(
        matches!(
            world.get::<CombatOrder>(alien),
            Some(CombatOrder::AttackMove { destination, .. })
                if Footprint::new(GridPos::new(30, 14), 4, 4).is_immediately_adjacent(*destination)
        ),
        "expected retry toward the Research Center, order={:?}, position={:?}, route={:?}",
        world.get::<CombatOrder>(alien),
        world.get::<SimPosition>(alien),
        world.get::<MoveOrder>(alien)
    );
    assert!(world.get::<MoveOrder>(alien).is_some());
}

#[test]
fn sealed_150_aliens_suppress_static_fallback_probes_until_the_map_changes() {
    let mut world = World::new();
    let mut map = GridMap::new(32, 32);
    add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::ResearchCenter,
        GridPos::new(24, 14),
        true,
    );
    for y in 0..map.height() {
        map.set_blocked(GridPos::new(16, y), true);
    }
    let mut id = 1;
    for y in 0..map.height() {
        for x in 0..16 {
            let cell = GridPos::new(x, y);
            if id > MAX_LIVE_ALIENS {
                break;
            }
            add_alien(&mut world, UnitId(id), &map, cell);
            id += 1;
        }
        if id > MAX_LIVE_ALIENS {
            break;
        }
    }
    assert_eq!(
        live_alien_ids(&world, TeamId(2)).len(),
        MAX_LIVE_ALIENS as usize
    );

    retry_stranded_aliens(&mut world, &mut map);
    let calls_after_first_probe = map.path_call_count();
    println!(
        "HPA450_SEALED census={} initial_failed_probe_calls={}",
        live_alien_ids(&world, TeamId(2)).len(),
        calls_after_first_probe
    );
    assert!(
        (1..=2).contains(&calls_after_first_probe),
        "one failed A* plus one shared component flood must answer the whole sealed retry pass: {calls_after_first_probe}"
    );
    assert!(live_alien_ids(&world, TeamId(2)).into_iter().all(|id| {
        let entity = world.resource::<UnitIndex>().entity(id).unwrap();
        world
            .get::<FailedFallbackRevision>(entity)
            .is_some_and(|failed| failed.0 == map.revision())
    }));

    world.insert_resource(WaveState {
        elapsed: 20.0,
        next_wave: 2,
    });
    for _ in 0..3 {
        step_waves(&mut world, &mut map, 1.0);
        assert_eq!(
            map.path_call_count(),
            calls_after_first_probe,
            "unchanged failed revisions suppress core and fallback A*"
        );
    }

    map.set_blocked(GridPos::new(16, 16), false);
    let before_recovery = map.path_call_count();
    step_waves(&mut world, &mut map, 1.0);
    assert!(map.path_call_count() > before_recovery);
    assert!(live_alien_ids(&world, TeamId(2)).into_iter().any(|id| {
        world
            .resource::<UnitIndex>()
            .entity(id)
            .is_some_and(|entity| world.get::<MoveOrder>(entity).is_some())
    }));
}

#[test]
fn transiently_reserved_fallback_slots_do_not_cache_a_static_failure() {
    let mut world = World::new();
    let mut map = GridMap::new(16, 12);
    add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::ResearchCenter,
        GridPos::new(12, 4),
        true,
    );
    let wall = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(2),
        BuildingKind::Wall,
        GridPos::new(4, 4),
        true,
    );
    for y in 0..map.height() {
        map.set_blocked(GridPos::new(8, y), true);
    }
    let alien = add_alien(&mut world, UnitId(1), &map, GridPos::new(1, 4));
    let footprint = *world.get::<Footprint>(wall).unwrap();
    assert!(
        approach_slots(
            &map,
            footprint,
            &HashSet::new(),
            footprint.perimeter_cells().len()
        )
        .into_iter()
        .any(|slot| map.find_path(TeamId(2), GridPos::new(1, 4), slot).is_some())
    );

    let mut blocker_id = 2;
    for y in 0..map.height() {
        for x in 0..map.width() {
            let cell = GridPos::new(x, y);
            if map.is_walkable(cell) {
                add_alien(&mut world, UnitId(blocker_id), &map, cell);
                blocker_id += 1;
            }
        }
    }

    retry_stranded_aliens(&mut world, &mut map);

    assert!(world.get::<FailedFallbackRevision>(alien).is_none());
    assert!(world.get::<CombatOrder>(alien).is_none());
    assert!(world.get::<MoveOrder>(alien).is_none());
}

#[test]
fn siege_path_calls_are_measured_for_150_aliens_on_a_wall_ring_revision_bump() {
    let mut world = World::new();
    let mut map = GridMap::new(40, 40);
    add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::ResearchCenter,
        GridPos::new(18, 18),
        true,
    );
    let mut wall_cells = Vec::new();
    let mut building_id = 2;
    for y in 6..34 {
        for x in 6..34 {
            if x != 6 && x != 33 && y != 6 && y != 33 {
                continue;
            }
            let cell = GridPos::new(x, y);
            let entity = add_team_one_building(
                &mut world,
                &mut map,
                BuildingId(building_id),
                BuildingKind::Wall,
                cell,
                true,
            );
            wall_cells.push((cell, entity));
            building_id += 1;
        }
    }

    let mut start_cells = Vec::new();
    for along in 8..33 {
        for depth in 0..5 {
            start_cells.extend([
                GridPos::new(depth, along),
                GridPos::new(39 - depth, along),
                GridPos::new(along, depth),
                GridPos::new(along, 39 - depth),
            ]);
        }
    }
    for (index, cell) in start_cells
        .into_iter()
        .take(MAX_LIVE_ALIENS as usize)
        .enumerate()
    {
        add_alien(&mut world, UnitId(index as u32 + 1), &map, cell);
    }
    assert_eq!(
        live_alien_ids(&world, TeamId(2)).len(),
        MAX_LIVE_ALIENS as usize
    );

    world.insert_resource(VisibilityMap::default());
    refresh_visibility(&mut world, &map);
    retry_stranded_aliens(&mut world, &mut map);
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    let live = live_alien_ids(&world, TeamId(2));
    let attacking = live
        .iter()
        .filter(|id| {
            world
                .resource::<UnitIndex>()
                .entity(**id)
                .is_some_and(|entity| {
                    matches!(
                        world.get::<CombatOrder>(entity),
                        Some(CombatOrder::AttackMove { .. })
                    )
                })
        })
        .count();
    let engaged = live
        .iter()
        .filter(|id| {
            world
                .resource::<UnitIndex>()
                .entity(**id)
                .is_some_and(|entity| {
                    matches!(
                        world.get::<CombatOrder>(entity),
                        Some(CombatOrder::AttackMove {
                            target: Some(CombatTarget::Building(_)),
                            ..
                        })
                    )
                })
        })
        .count();
    let moving = live
        .iter()
        .filter(|id| {
            world
                .resource::<UnitIndex>()
                .entity(**id)
                .is_some_and(|entity| world.get::<MoveOrder>(entity).is_some())
        })
        .count();
    assert!(attacking > 0 && engaged > 0 && moving > 0);

    let wall = wall_cells
        .iter()
        .find(|(cell, _)| *cell == GridPos::new(6, 20))
        .map(|(_, entity)| *entity)
        .unwrap();
    let revision = map.revision();
    let before = map.path_call_count();
    destroy_building(&mut world, &mut map, wall);
    assert_eq!(map.revision(), revision + 1);
    let revision_after_breach = map.revision();
    let cycle_started = std::time::Instant::now();
    let mut retry_boundary_path_calls = 0;
    let mut retry_boundary_elapsed_us = 0;
    for tick in 0..20 {
        let wave_step_calls = map.path_call_count();
        let wave_step_started = std::time::Instant::now();
        step_waves(&mut world, &mut map, SIM_STEP_SECONDS);
        if tick == 19 {
            retry_boundary_path_calls = map.path_call_count() - wave_step_calls;
            retry_boundary_elapsed_us = wave_step_started.elapsed().as_micros();
        }
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        refresh_visibility(&mut world, &map);
    }
    let cycle_elapsed_us = cycle_started.elapsed().as_micros();
    let cycle_path_calls = map.path_call_count() - before;
    let combat_movement_path_calls = cycle_path_calls - retry_boundary_path_calls;
    let revisions_during_cycle = map.revision() - revision_after_breach;
    assert!(cycle_path_calls > 0);
    assert_eq!(world.resource::<WaveState>().elapsed.floor(), 1.0);
    println!(
        "HPA450_SIEGE census={} attack_move_orders={} engaged={} active_routes={} breach_revision_bumps=1 cycle_seconds=1.0 ticks=20 cycle_path_calls={} retry_boundary_path_calls={} combat_movement_path_calls={} cycle_elapsed_us={} retry_boundary_elapsed_us={} revisions_during_cycle={}",
        live.len(),
        attacking,
        engaged,
        moving,
        cycle_path_calls,
        retry_boundary_path_calls,
        combat_movement_path_calls,
        cycle_elapsed_us,
        retry_boundary_elapsed_us,
        revisions_during_cycle
    );
}

#[test]
fn a_pursuit_sealed_at_the_static_map_stays_retry_eligible() {
    let mut world = World::new();
    let mut map = GridMap::new(32, 24);
    let alien = add_alien(&mut world, UnitId(1), &map, GridPos::new(4, 12));
    add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::ResearchCenter,
        GridPos::new(24, 10),
        true,
    );
    // An impassable column seals the core; a lone wall stays reachable.
    for y in 0..map.height() {
        map.set_blocked(GridPos::new(16, y), true);
    }
    let reachable = add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(2),
        BuildingKind::Wall,
        GridPos::new(8, 12),
        true,
    );
    let reachable_footprint = *world.get::<Footprint>(reachable).unwrap();

    // The alien acquired the core through its AttackMove and stands outside
    // the seal: pursuit finds no reachable approach slot and stamps the
    // failure — before the stamp existed it re-ran the search every tick
    // while the retry saw `target: Some(_)` as busy and never retasked it.
    world.entity_mut(alien).insert(CombatOrder::AttackMove {
        destination: GridPos::new(24, 8),
        target: Some(CombatTarget::Building(BuildingId(1))),
        last_target_cell: None,
    });
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        world
            .get::<PursuitBlocked>(alien)
            .is_some_and(|blocked| blocked.revision == map.revision()),
        "the sealed pursuit records its failure"
    );

    retry_stranded_aliens(&mut world, &mut map);
    let CombatOrder::AttackMove {
        destination,
        target: None,
        ..
    } = world.get::<CombatOrder>(alien).unwrap()
    else {
        panic!("a pursuit-blocked alien must be retasked to a reachable structure")
    };
    assert!(
        reachable_footprint.is_immediately_adjacent(*destination),
        "the retask heads for the nearest reachable structure"
    );
    assert_eq!(
        world.get::<FallbackObjective>(alien).unwrap().0,
        BuildingId(2)
    );
}

#[test]
fn a_stale_sealed_pursuit_stamp_for_another_target_keeps_the_engaged_attack_order() {
    let mut world = World::new();
    let mut map = GridMap::new(16, 16);
    let alien = add_alien(&mut world, UnitId(1), &map, GridPos::new(4, 5));
    add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::Wall,
        GridPos::new(10, 10),
        true,
    );
    add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(2),
        BuildingKind::Wall,
        GridPos::new(4, 4),
        true,
    );
    // The alien is already inside Swarmer range of Building 2. Its sealed
    // stamp belongs to an earlier pursuit of Building 1, so it must not
    // make the wave retry treat this in-range attack as a blocked pursuit.
    let order = CombatOrder::AttackMove {
        destination: GridPos::new(4, 5),
        target: Some(CombatTarget::Building(BuildingId(2))),
        last_target_cell: None,
    };
    world.entity_mut(alien).insert(order.clone());
    world.entity_mut(alien).insert(PursuitBlocked {
        target: CombatTarget::Building(BuildingId(1)),
        cell: GridPos::new(10, 10),
        revision: map.revision(),
        slots: Vec::new(),
        sealed: true,
    });

    retry_stranded_aliens(&mut world, &mut map);

    assert_eq!(world.get::<CombatOrder>(alien), Some(&order));
    assert!(world.get::<MoveOrder>(alien).is_none());
}

#[test]
fn a_stale_sealed_pursuit_stamp_for_a_moved_unit_target_keeps_the_engaged_attack_order() {
    let mut world = World::new();
    let mut map = GridMap::new(16, 16);
    let alien = add_alien(&mut world, UnitId(1), &map, GridPos::new(4, 5));
    add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::Wall,
        GridPos::new(14, 14),
        true,
    );
    spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        map.cell_center(GridPos::new(4, 4)),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    // The alien is already inside Swarmer range of the worker. Its sealed
    // stamp belongs to the same unit, but at the cell that unit has since
    // left, so it must not make the wave retry treat this in-range attack
    // as a blocked pursuit.
    let order = CombatOrder::AttackMove {
        destination: GridPos::new(4, 5),
        target: Some(CombatTarget::Unit(UnitId(2))),
        last_target_cell: None,
    };
    world.entity_mut(alien).insert(order.clone());
    world.entity_mut(alien).insert(PursuitBlocked {
        target: CombatTarget::Unit(UnitId(2)),
        cell: GridPos::new(12, 12),
        revision: map.revision(),
        slots: Vec::new(),
        sealed: true,
    });

    retry_stranded_aliens(&mut world, &mut map);

    assert_eq!(world.get::<CombatOrder>(alien), Some(&order));
    assert!(world.get::<MoveOrder>(alien).is_none());
}

/// A reservation-dependent pursuit stamp must not make the wave retry
/// replace the alien's attack order across the wave/combat tick
/// boundary: only a fully sealed stamp is retry-eligible. The alien
/// waits for a slot to free, then combat assigns the pursuit leg.
#[test]
fn reservation_dependent_pursuit_stamp_keeps_attack_order_across_wave_retry() {
    let mut world = World::new();
    let mut map = GridMap::new(32, 64);
    let alien = add_alien(&mut world, UnitId(1), &map, GridPos::new(4, 32));
    add_team_one_building(
        &mut world,
        &mut map,
        BuildingId(1),
        BuildingKind::Wall,
        GridPos::new(16, 32),
        true,
    );
    // Seal the east approach slots (17, 31..=33) in a pocket, exactly as
    // in the combat crowded-siege test.
    for y in 0..map.height() {
        map.set_blocked(GridPos::new(18, y), true);
        if !(31..=33).contains(&y) {
            map.set_blocked(GridPos::new(17, y), true);
        }
    }
    map.set_blocked(GridPos::new(16, 31), true);
    map.set_blocked(GridPos::new(16, 33), true);
    // Team-1 workers stand on every reachable (west) approach slot, so
    // the only unreserved candidates are the unreachable pocket slots.
    let mut freed_blocker = None;
    for (i, slot) in [
        GridPos::new(15, 31),
        GridPos::new(15, 32),
        GridPos::new(15, 33),
    ]
    .iter()
    .enumerate()
    {
        let entity = spawn_unit(
            &mut world,
            UnitId(10 + i as u32),
            TeamId(1),
            map.cell_center(*slot),
            UnitKind::Worker,
            unit_spec(UnitKind::Worker).speed,
        );
        if i == 1 {
            freed_blocker = Some(entity);
        }
    }
    world.entity_mut(alien).insert(CombatOrder::AttackMove {
        destination: GridPos::new(15, 32),
        target: Some(CombatTarget::Building(BuildingId(1))),
        last_target_cell: None,
    });

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        world
            .get::<PursuitBlocked>(alien)
            .is_some_and(|blocked| { blocked.revision == map.revision() && !blocked.sealed }),
        "the crowded pursuit stamps as reservation-dependent, not sealed"
    );
    assert!(world.get::<MoveOrder>(alien).is_none());
    let order_before = world.get::<CombatOrder>(alien).unwrap().clone();

    // The scheduled wave retry fires: the alien is busy on its attack
    // order, so the retry must neither replace it nor search.
    world.insert_resource(WaveState {
        elapsed: 20.95,
        next_wave: 2,
    });
    let calls_before = map.path_call_count();
    step_waves(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        world.get::<CombatOrder>(alien),
        Some(&order_before),
        "wave retry replaced a reservation-dependent attack order"
    );
    assert!(world.get::<MoveOrder>(alien).is_none());
    assert_eq!(
        map.path_call_count(),
        calls_before,
        "wave retry searched for a reservation-dependent pursuit"
    );

    // The stamp itself survives the retry boundary, still
    // reservation-dependent, and one more combat tick while every
    // reachable slot is still held runs no flood at all: the stamp —
    // not the retry — is what suppresses the search.
    assert!(
        world
            .get::<PursuitBlocked>(alien)
            .is_some_and(|blocked| { blocked.revision == map.revision() && !blocked.sealed }),
        "the reservation-dependent stamp must remain across the wave retry"
    );
    let calls_before_tick = map.path_call_count();
    let nodes_before_tick = map.path_node_count();
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        map.path_call_count(),
        calls_before_tick,
        "combat re-searched while the crowded slots were still held"
    );
    assert_eq!(
        map.path_node_count(),
        nodes_before_tick,
        "combat expanded search nodes while the crowded slots were still held"
    );
    assert_eq!(
        world.get::<CombatOrder>(alien),
        Some(&order_before),
        "the crowded combat tick changed the waiting attack order"
    );
    assert!(world.get::<MoveOrder>(alien).is_none());

    // The slot frees by movement: combat reopens the flood and assigns
    // the pursuit leg on the next tick, stamp cleared.
    world
        .entity_mut(freed_blocker.unwrap())
        .insert(SimPosition::new(map.cell_center(GridPos::new(4, 60))));
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        world.get::<MoveOrder>(alien).is_some(),
        "a freed slot replans the waiting pursuit"
    );
    assert!(world.get::<PursuitBlocked>(alien).is_none());
}

#[test]
fn a_recorded_fallback_failure_does_not_suppress_a_mobile_objective() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    let alien = add_alien(&mut world, UnitId(1), &map, GridPos::new(4, 12));
    let human = crate::commands::spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        map.cell_center(GridPos::new(20, 12)),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    // The human starts sealed behind an impassable column: the objective
    // dispatch and the structure-free fallback both fail at this revision.
    for y in 0..map.height() {
        map.set_blocked(GridPos::new(16, y), true);
    }
    retry_stranded_aliens(&mut world, &mut map);
    assert!(
        world
            .get::<FailedFallbackRevision>(alien)
            .is_some_and(|failed| failed.0 == map.revision()),
        "the failed probe is recorded at the current revision"
    );
    assert!(world.get::<MoveOrder>(alien).is_none());

    // The objective is anchored on a live unit: it walking back to the
    // reachable side makes the alien dispatchable again at the SAME
    // revision — the stamp must not freeze it until an unrelated map edit.
    world.get_mut::<SimPosition>(human).unwrap().current = map.cell_center(GridPos::new(14, 12));
    retry_stranded_aliens(&mut world, &mut map);
    let order = world
        .get::<MoveOrder>(alien)
        .expect("a mobile objective reopens the retry despite the same-revision stamp");
    assert!(order.goal.x <= 15, "the retask stays on the reachable side");
    assert_eq!(order.last_failed_replan, None);
    assert!(world.get::<FailedFallbackRevision>(alien).is_none());
}

/// Launches wave 100 exactly as the benchmark extension does — the
/// `WaveState` deadline for wave 100, then one fixed step — returning the
/// path-search counters and wall time spent inside that launch step only.
fn launch_wave_100(world: &mut World, map: &mut GridMap) -> (u64, u64, f64) {
    world.insert_resource(WaveState {
        elapsed: wave_deadline(100),
        next_wave: 100,
    });
    let calls_before = map.path_call_count();
    let nodes_before = map.path_node_count();
    let started = std::time::Instant::now();
    step_waves(world, map, SIM_STEP_SECONDS);
    let elapsed_ms = started.elapsed().as_secs_f64() * 1_000.0;
    (
        map.path_call_count() - calls_before,
        map.path_node_count() - nodes_before,
        elapsed_ms,
    )
}

/// Advances the wave clock one fixed step at a time until the next
/// scheduled whole-second retry fires, returning the path counters spent
/// inside that retry step only.
fn step_to_next_scheduled_retry(world: &mut World, map: &mut GridMap) -> (u64, u64) {
    for _ in 0..40 {
        let previous_floor = world.resource::<WaveState>().elapsed.floor();
        let calls_before = map.path_call_count();
        let nodes_before = map.path_node_count();
        step_waves(world, map, SIM_STEP_SECONDS);
        if world.resource::<WaveState>().elapsed.floor() > previous_floor {
            return (
                map.path_call_count() - calls_before,
                map.path_node_count() - nodes_before,
            );
        }
    }
    panic!("no scheduled retry fired within 40 wave steps");
}

/// A sealed wave-100 launch on the starting wall: the first blocked core
/// order pays one exhausted A* plus one component flood, the batch memo
/// answers the rest, and the assigned aliens fall back to reachable ring
/// segments while the crowded-out batch stays blocked. The intact retry,
/// a natural combat breach, the post-breach retry and the same launch on
/// the bare seed for comparison are measured alongside; timing is
/// informational only.
#[test]
fn sealed_wave_100_launch_on_the_starting_wall_bounds_path_searches() {
    let fixture = MapFixture::battlefield();

    // Sealed launch on the walled seed, with the fresh fog the runtime has.
    let mut sealed_map = fixture.map.clone();
    let mut sealed_world = World::new();
    seed_survival(&mut sealed_world, &mut sealed_map, &fixture);
    sealed_world.insert_resource(VisibilityMap::default());
    refresh_visibility(&mut sealed_world, &sealed_map);
    let (sealed_calls, sealed_nodes, sealed_ms) =
        launch_wave_100(&mut sealed_world, &mut sealed_map);

    let aliens = live_alien_ids(&sealed_world, TeamId(2));
    assert_eq!(aliens.len(), 150);
    let exterior =
        (MAP_WIDTH * MAP_HEIGHT - STARTING_WALL_SIDE_LENGTH * STARTING_WALL_SIDE_LENGTH) as u64;
    assert!(
        sealed_calls <= aliens.len() as u64 + 2,
        "sealed launch searches: calls={sealed_calls}, aliens={}, nodes={sealed_nodes}, \
         launch_ms={sealed_ms:.3}",
        aliens.len()
    );
    assert!(
        sealed_nodes <= 3 * exterior,
        "sealed launch nodes: nodes={sealed_nodes}, exterior={exterior}, calls={sealed_calls}, \
         launch_ms={sealed_ms:.3}"
    );

    // Every expected zone receives aliens at its anchor.
    let spawn_cells: Vec<GridPos> = aliens
        .iter()
        .map(|id| {
            let entity = sealed_world.resource::<UnitIndex>().entity(*id).unwrap();
            sealed_map.world_to_cell(sealed_world.get::<SimPosition>(entity).unwrap().current)
        })
        .collect();
    for zone in zones_for(100) {
        let anchor = zone.anchor();
        assert!(
            spawn_cells
                .iter()
                .any(|cell| (cell.x - anchor.x).abs() <= 2 && (cell.y - anchor.y).abs() <= 2),
            "no wave-100 alien spawned near the {zone:?} anchor at {anchor:?}"
        );
    }

    // Actual fallback orders: an ordinary targetless AttackMove with a
    // march route and a recorded ring-segment objective. Aliens crowded
    // out by already-claimed fallback slots stay orderless (the existing
    // destination-slot crowding path); how many depends on slot claiming,
    // so the assertions pin the required behavior — every tasked alien
    // holds a fallback route, every other alien is orderless — not a
    // census of today's crowding outcome.
    let ring_ids: std::collections::HashSet<BuildingId> = (2..=397).map(BuildingId).collect();
    let mut fallback = 0_usize;
    let mut marching = 0_usize;
    let mut blocked: Vec<UnitId> = Vec::new();
    for id in &aliens {
        let entity = sealed_world.resource::<UnitIndex>().entity(*id).unwrap();
        let is_fallback = matches!(
            sealed_world.get::<CombatOrder>(entity),
            Some(CombatOrder::AttackMove { target: None, .. })
        ) && sealed_world
            .get::<FallbackObjective>(entity)
            .is_some_and(|objective| ring_ids.contains(&objective.0));
        let has_move = sealed_world.get::<MoveOrder>(entity).is_some();
        if is_fallback {
            fallback += 1;
        }
        if has_move {
            marching += 1;
        }
        if sealed_world.get::<CombatOrder>(entity).is_none() && !has_move {
            assert!(
                sealed_world.get::<FallbackObjective>(entity).is_none(),
                "orderless alien {id:?} carries a fallback objective"
            );
            blocked.push(*id);
        } else {
            assert!(
                is_fallback && has_move,
                "tasked alien {id:?} must hold a fallback AttackMove with a march route, \
                 order={:?}",
                sealed_world.get::<CombatOrder>(entity)
            );
        }
    }
    eprintln!(
        "HPA1352 sealed wave-100 launch: calls={sealed_calls} nodes={sealed_nodes} \
         ms={sealed_ms:.3} fallback={fallback}/150 marching={marching} blocked={blocked:?}"
    );
    assert!(
        fallback > 0,
        "no alien received a fallback order on the sealed map"
    );
    assert_eq!(marching, fallback);

    // Arrange the retry subject before the intact retries: prefer a
    // naturally launch-blocked alien (orderless, unstamped — the census
    // loop above asserts both) so the scheduled retries actually attempt
    // it instead of skipping a pre-stamped alien. If launch crowding left
    // nobody blocked, arrange one eligible subject explicitly: strip a
    // tasked alien's orders without stamping it, and keep its freed
    // fallback goal reserved through a far-away donor alien's MoveOrder —
    // stripping alone would free that goal and the intact retry would
    // simply re-task the subject.
    let blocked_revision = sealed_map.revision();
    let tagged = match blocked.first().copied() {
        Some(id) => id,
        None => {
            let source = aliens[0];
            let source_entity = sealed_world.resource::<UnitIndex>().entity(source).unwrap();
            let freed_goal = sealed_world
                .get::<MoveOrder>(source_entity)
                .expect("the arranged subject must start tasked")
                .goal;
            let source_pos = sealed_world
                .get::<SimPosition>(source_entity)
                .unwrap()
                .current;
            let donor = aliens
                .iter()
                .filter(|id| **id != source)
                .max_by(|left, right| {
                    let pos = |id: &UnitId| {
                        sealed_world
                            .get::<SimPosition>(
                                sealed_world.resource::<UnitIndex>().entity(*id).unwrap(),
                            )
                            .unwrap()
                            .current
                    };
                    pos(left)
                        .distance_squared(source_pos)
                        .total_cmp(&pos(right).distance_squared(source_pos))
                })
                .expect("a donor alien must exist");
            let donor_entity = sealed_world.resource::<UnitIndex>().entity(*donor).unwrap();
            {
                let mut stripped = sealed_world.entity_mut(source_entity);
                stripped.remove::<CombatOrder>();
                stripped.remove::<MoveOrder>();
                stripped.remove::<FallbackObjective>();
                stripped.remove::<PursuitBlocked>();
                stripped.remove::<FailedFallbackRevision>();
            }
            sealed_world.entity_mut(donor_entity).insert(MoveOrder {
                waypoints: vec![sealed_map.cell_center(freed_goal)],
                next: 0,
                goal: freed_goal,
                map_revision: blocked_revision,
                last_failed_replan: None,
                confine: None,
            });
            blocked.push(source);
            source
        }
    };
    let tagged_entity = sealed_world.resource::<UnitIndex>().entity(tagged).unwrap();
    assert!(
        sealed_world.get::<CombatOrder>(tagged_entity).is_none()
            && sealed_world.get::<MoveOrder>(tagged_entity).is_none()
            && sealed_world
                .get::<FallbackObjective>(tagged_entity)
                .is_none()
            && sealed_world.get::<PursuitBlocked>(tagged_entity).is_none()
            && sealed_world
                .get::<FailedFallbackRevision>(tagged_entity)
                .is_none(),
        "tagged alien {tagged:?} must be orderless and unstamped (retry-eligible) \
         before the intact retry"
    );
    assert_eq!(
        sealed_world.resource::<BuildingIndex>().iter().count(),
        397,
        "the ring must be intact when the blocked alien is arranged"
    );

    // Snapshot helper for the intact-retry phases below: (combat order,
    // move goal) per alien, so tasked orders can be proven untouched.
    let snapshot_orders = |world: &World| {
        aliens
            .iter()
            .map(|id| {
                let entity = world.resource::<UnitIndex>().entity(*id).unwrap();
                (
                    *id,
                    (
                        world.get::<CombatOrder>(entity).cloned(),
                        world.get::<MoveOrder>(entity).map(|order| order.goal),
                    ),
                )
            })
            .collect::<std::collections::HashMap<UnitId, (Option<CombatOrder>, Option<GridPos>)>>()
    };
    let assert_tasked_unchanged =
        |world: &World,
         before: &std::collections::HashMap<UnitId, (Option<CombatOrder>, Option<GridPos>)>,
         phase: &str| {
            for id in &aliens {
                if before[id].0.is_some() {
                    let entity = world.resource::<UnitIndex>().entity(*id).unwrap();
                    let now = (
                        world.get::<CombatOrder>(entity).cloned(),
                        world.get::<MoveOrder>(entity).map(|order| order.goal),
                    );
                    assert_eq!(
                        before[id], now,
                        "{phase} replaced the tasked order of {id:?}"
                    );
                }
            }
        };

    // Phase 1 — the next scheduled retry with the ring intact over the
    // naturally eligible batch, unstamped: every launch-blocked alien (or
    // the arranged subject) is attempted, and the batch memo must answer
    // the whole batch with bounded searches while tasked aliens keep
    // their fallback orders untouched. Bounds are by the eligible count,
    // so a repeated-search regression (one exhausted probe per alien)
    // fails here even though each individual bound looks permissive.
    sealed_world.insert_resource(RetryAttemptLog::default());
    let before_batch = snapshot_orders(&sealed_world);
    let (batch_calls, batch_nodes) =
        step_to_next_scheduled_retry(&mut sealed_world, &mut sealed_map);
    let batch_attempts = sealed_world
        .resource_mut::<RetryAttemptLog>()
        .0
        .split_off(0);
    eprintln!(
        "HPA1352 sealed intact batch retry: attempts={} calls={batch_calls} nodes={batch_nodes}",
        batch_attempts.len()
    );
    assert_eq!(
        batch_attempts.len(),
        blocked.len(),
        "intact batch retry attempts: attempts={batch_attempts:?}, eligible={blocked:?}"
    );
    for id in &blocked {
        assert!(
            batch_attempts.contains(id),
            "intact batch retry skipped eligible alien {id:?}: attempts={batch_attempts:?}"
        );
    }
    assert!(
        batch_calls <= blocked.len() as u64 + 2,
        "intact batch retry searches: calls={batch_calls}, eligible={}, nodes={batch_nodes}",
        blocked.len()
    );
    assert!(
        batch_nodes <= 3 * exterior,
        "intact batch retry nodes: nodes={batch_nodes}, exterior={exterior}"
    );
    assert_tasked_unchanged(&sealed_world, &before_batch, "intact batch retry");
    assert!(
        sealed_world.get::<CombatOrder>(tagged_entity).is_none()
            && sealed_world.get::<MoveOrder>(tagged_entity).is_none()
            && sealed_world
                .get::<FallbackObjective>(tagged_entity)
                .is_none()
            && sealed_world
                .get::<FailedFallbackRevision>(tagged_entity)
                .is_none(),
        "tagged alien {tagged:?} must stay blocked and unstamped through the intact batch retry"
    );

    // Phase 2 — isolated tagged-alien proof: stamp every other
    // still-orderless alien at the intact revision so the tagged alien is
    // the sole retry-eligible subject of the next scheduled retry. The
    // searches counted there are attributable to its attempt alone — the
    // sealed core probe pays path work and leaves it orderless with no
    // fallback objective at the unchanged intact revision. The march
    // below runs no wave retries, so it stays blocked until the breach;
    // the post-breach retry check then verifies this same alien becomes
    // eligible.
    for id in &aliens {
        if *id == tagged {
            continue;
        }
        let entity = sealed_world.resource::<UnitIndex>().entity(*id).unwrap();
        if sealed_world.get::<CombatOrder>(entity).is_none()
            && sealed_world.get::<MoveOrder>(entity).is_none()
        {
            sealed_world
                .entity_mut(entity)
                .insert(FailedFallbackRevision(blocked_revision));
        }
    }
    let before_isolated = snapshot_orders(&sealed_world);
    let (isolated_calls, isolated_nodes) =
        step_to_next_scheduled_retry(&mut sealed_world, &mut sealed_map);
    let isolated_attempts = sealed_world
        .resource_mut::<RetryAttemptLog>()
        .0
        .split_off(0);
    eprintln!(
        "HPA1352 sealed intact isolated retry: attempts={isolated_attempts:?} \
         calls={isolated_calls} nodes={isolated_nodes}"
    );
    assert_tasked_unchanged(&sealed_world, &before_isolated, "intact isolated retry");
    assert_eq!(
        isolated_attempts,
        vec![tagged],
        "isolated intact retry must attempt only the tagged alien"
    );
    assert!(
        isolated_calls >= 1 && isolated_nodes > 0,
        "intact retry never attempted the tagged alien: calls={isolated_calls}, nodes={isolated_nodes}"
    );
    assert!(
        isolated_calls <= 3,
        "sole-subject intact retry searches: calls={isolated_calls} (one exhausted A* \
         plus one component flood, plus slack), nodes={isolated_nodes}"
    );
    assert_eq!(sealed_map.revision(), blocked_revision);
    assert!(
        sealed_world.get::<CombatOrder>(tagged_entity).is_none()
            && sealed_world.get::<MoveOrder>(tagged_entity).is_none()
            && sealed_world
                .get::<FallbackObjective>(tagged_entity)
                .is_none(),
        "tagged alien {tagged:?} must stay blocked (orderless, no fallback objective) \
         through the intact retry"
    );
    eprintln!(
        "HPA1352 tagged blocked alien {tagged:?} captured through the intact retry at \
         revision {blocked_revision}: calls={isolated_calls} nodes={isolated_nodes}"
    );

    // March the horde naturally until a ring segment dies through combat.
    let interior = starting_wall_interior();
    let inside_interior = |cell: GridPos| {
        cell.x >= interior.anchor.x
            && cell.x < interior.anchor.x + i32::from(interior.width)
            && cell.y >= interior.anchor.y
            && cell.y < interior.anchor.y + i32::from(interior.height)
    };
    let mut ring_alive: std::collections::HashMap<
        BuildingId,
        (bevy::prelude::Entity, GridPos, BuildingKind),
    > = sealed_world
        .resource::<BuildingIndex>()
        .iter()
        .filter_map(|(id, entity)| {
            sealed_world.get::<Building>(*entity).and_then(|building| {
                matches!(building.kind, BuildingKind::Wall | BuildingKind::Gate).then_some((
                    *id,
                    *entity,
                    building.kind,
                ))
            })
        })
        .map(|(id, entity, kind)| {
            let cell = sealed_world.get::<Footprint>(entity).unwrap().anchor;
            (id, (entity, cell, kind))
        })
        .collect();
    let mut first_death: Option<(BuildingId, GridPos, BuildingKind)> = None;
    let mut march_ticks = 0_usize;
    let march_started = std::time::Instant::now();
    for _ in 0..4_000 {
        // Fixed-tick march composition (combat → movement → visibility,
        // the canonical relative order): omitting the wave step keeps the
        // scheduled retries isolated to the measured crossings above and
        // below. Crowded pursuit is bounded per tick by the
        // `PursuitBlocked` candidate stamp (see
        // `crowded_siege_pursuit_with_unreachable_candidates_...` in
        // combat tests), so the march runs at the normal 0.05 s cadence.
        crate::combat::step_combat(&mut sealed_world, &mut sealed_map, SIM_STEP_SECONDS);
        crate::movement::step_movement(&mut sealed_world, &sealed_map, SIM_STEP_SECONDS);
        refresh_visibility(&mut sealed_world, &sealed_map);
        march_ticks += 1;
        let mut destroyed: Vec<(BuildingId, GridPos, BuildingKind)> = ring_alive
            .iter()
            .filter(|(_, (entity, _, _))| sealed_world.get::<Building>(*entity).is_none())
            .map(|(id, (_, cell, kind))| (*id, *cell, *kind))
            .collect();
        destroyed.sort_by_key(|(id, _, _)| id.0);
        if let Some(death) = destroyed.into_iter().next() {
            ring_alive.remove(&death.0);
            first_death = Some(death);
            break;
        }
    }
    let march_ms = march_started.elapsed().as_secs_f64() * 1_000.0;
    let (dead_id, gap_cell, dead_kind) =
        first_death.expect("no ring segment died through combat within 200 simulated seconds");
    eprintln!(
        "HPA1352 first ring death through combat: {dead_kind:?} {dead_id:?} at {gap_cell:?} \
         after {march_ticks} march ticks ({march_ms:.3} ms)"
    );
    assert!(
        sealed_map.is_traversable_for(TeamId(2), gap_cell),
        "the destroyed segment left no traversable gap at {gap_cell:?}"
    );

    // The next scheduled retry after the breach: the alien captured
    // blocked while the ring was intact is eligible again, receives a
    // viable core order routed through the opened boundary, and makes
    // progress. It stayed orderless through the march (no wave retries
    // run there), at a newer revision than its capture.
    assert!(
        sealed_world.get::<CombatOrder>(tagged_entity).is_none()
            && sealed_world.get::<MoveOrder>(tagged_entity).is_none(),
        "tagged alien {tagged:?} is no longer blocked at the breach freeze"
    );
    assert!(
        sealed_map.revision() > blocked_revision,
        "the breach must advance the revision past the blocked capture"
    );
    let tagged_start = sealed_world
        .get::<SimPosition>(tagged_entity)
        .unwrap()
        .current;
    let before_orders: std::collections::HashMap<UnitId, (Option<CombatOrder>, Option<GridPos>)> =
        aliens
            .iter()
            .map(|id| {
                let entity = sealed_world.resource::<UnitIndex>().entity(*id).unwrap();
                (
                    *id,
                    (
                        sealed_world.get::<CombatOrder>(entity).cloned(),
                        sealed_world
                            .get::<MoveOrder>(entity)
                            .map(|order| order.goal),
                    ),
                )
            })
            .collect();
    let (retry_calls, retry_nodes) =
        step_to_next_scheduled_retry(&mut sealed_world, &mut sealed_map);
    let changed = aliens
        .iter()
        .filter(|id| {
            let entity = sealed_world.resource::<UnitIndex>().entity(**id).unwrap();
            let now = (
                sealed_world.get::<CombatOrder>(entity).cloned(),
                sealed_world
                    .get::<MoveOrder>(entity)
                    .map(|order| order.goal),
            );
            before_orders[id] != now
        })
        .count() as u64;
    eprintln!(
        "HPA1352 post-breach retry: calls={retry_calls} nodes={retry_nodes} \
         changed={changed} tagged={tagged:?}"
    );
    assert!(changed >= 1, "the post-breach retry retasked nobody");
    assert!(
        retry_calls <= changed + 2,
        "post-breach retry searches: calls={retry_calls}, changed={changed}, nodes={retry_nodes}"
    );
    // Measured route cost is ~6.3k expanded nodes per retasked alien
    // (spawn edge to a core slot through the gap); the bound reserves one
    // exterior flood plus 8k nodes per changed alien.
    assert!(
        retry_nodes <= exterior + changed * 8_192,
        "post-breach retry nodes: nodes={retry_nodes}, changed={changed}, exterior={exterior}"
    );
    let tagged_order = sealed_world.get::<CombatOrder>(tagged_entity);
    assert!(
        matches!(
            tagged_order,
            Some(CombatOrder::AttackMove { target: None, .. })
        ),
        "tagged alien {tagged:?} must hold a viable AttackMove after the retry, got {tagged_order:?}"
    );
    let tagged_move = sealed_world
        .get::<MoveOrder>(tagged_entity)
        .expect("tagged alien holds a march route after the retry");
    assert!(
        inside_interior(tagged_move.goal),
        "tagged route goal {:?} is not inside the wall square",
        tagged_move.goal
    );
    assert!(
        tagged_move
            .waypoints
            .contains(&sealed_map.cell_center(gap_cell)),
        "tagged route must cross the opened boundary {gap_cell:?}"
    );
    let mut progressed = false;
    for _ in 0..600 {
        crate::movement::step_movement(&mut sealed_world, &sealed_map, SIM_STEP_SECONDS);
        let now = sealed_world
            .get::<SimPosition>(tagged_entity)
            .unwrap()
            .current;
        if now.distance(tagged_start) > 20.0 {
            progressed = true;
            break;
        }
    }
    assert!(
        progressed,
        "tagged alien {tagged:?} made no progress after retargeting"
    );
    eprintln!(
        "HPA1352 tagged alien progress: from {tagged_start:?} to {:?}",
        sealed_world
            .get::<SimPosition>(tagged_entity)
            .unwrap()
            .current
    );

    // The same launch on the bare seed, measured the same way, for the
    // in-process comparison. Its orders reach the core directly.
    let (mut bare_world, mut bare_map) = seeded_world();
    bare_world.insert_resource(VisibilityMap::default());
    refresh_visibility(&mut bare_world, &bare_map);
    let (bare_calls, bare_nodes, bare_ms) = launch_wave_100(&mut bare_world, &mut bare_map);
    assert_eq!(live_alien_ids(&bare_world, TeamId(2)).len(), 150);
    eprintln!(
        "HPA1352 bare wave-100 launch: calls={bare_calls} nodes={bare_nodes} ms={bare_ms:.3}"
    );
}

/// The natural breach journey on the walled seed: idle workers, ordinary
/// waves, fallback AttackMove, combat damage, a segment death opening a
/// traversable gap, interior entry, core damage and Team 2 Defeat — no
/// direct kills, teleports or scripted results. Milestones are logged in
/// simulated seconds from the first launch. Ignored in the fast suite;
/// run in release like the survival-balance guard.
#[test]
#[ignore = "thousands of fixed ticks to natural Defeat; run manually in release: cargo test -p grus-sim --release --locked --lib starting_wall_breach_journey_ends_in_defeat_before_wave_40 -- --ignored --nocapture"]
fn starting_wall_breach_journey_ends_in_defeat_before_wave_40() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_survival(&mut world, &mut map, &fixture);
    world.insert_resource(VisibilityMap::default());
    world.insert_resource(MatchSession {
        phase: MatchPhase::Start,
    });
    refresh_visibility(&mut world, &map);
    start_match(&mut world);
    assert_eq!(world.resource::<MatchSession>().phase, MatchPhase::Playing);

    // The authored ring, snapshotted once: workers stay idle and nothing
    // builds, so a ring id absent from `Building` was destroyed by combat.
    let mut ring: std::collections::HashMap<
        BuildingId,
        (bevy::prelude::Entity, GridPos, BuildingKind),
    > = world
        .resource::<BuildingIndex>()
        .iter()
        .filter_map(|(id, entity)| {
            world.get::<Building>(*entity).and_then(|building| {
                matches!(building.kind, BuildingKind::Wall | BuildingKind::Gate).then_some((
                    *id,
                    *entity,
                    building.kind,
                ))
            })
        })
        .map(|(id, entity, kind)| {
            let cell = world.get::<Footprint>(entity).unwrap().anchor;
            (id, (entity, cell, kind))
        })
        .collect();
    assert_eq!(ring.len(), 396);
    let ring_by_cell: std::collections::HashMap<GridPos, BuildingId> =
        ring.iter().map(|(id, (_, cell, _))| (*cell, *id)).collect();

    let interior = starting_wall_interior();
    let inside_interior = |cell: GridPos| {
        cell.x >= interior.anchor.x
            && cell.x < interior.anchor.x + i32::from(interior.width)
            && cell.y >= interior.anchor.y
            && cell.y < interior.anchor.y + i32::from(interior.height)
    };
    let start = MapFixture::team_starts()[0];
    let core_footprint = Footprint::new(start.research_center_anchor, 4, 4);
    let core_slots = approach_slots(&map, core_footprint, &HashSet::new(), usize::MAX);
    assert!(!core_slots.is_empty());
    let core_center_cell = GridPos::new(
        start.research_center_anchor.x + 2,
        start.research_center_anchor.y + 2,
    );
    let core_max_health = building_spec(BuildingKind::ResearchCenter).max_health;
    let gate_cell = starting_wall_gates()[0];

    let tick_cap = (wave_deadline(40) / f64::from(SIM_STEP_SECONDS)).ceil() as usize;
    let mut simulated = 0.0_f64;
    let mut last_event = "seeded; awaiting the first launch".to_string();
    let mut first_launch: Option<f64> = None;
    let mut first_fallback: Option<(f64, UnitId, BuildingId)> = None;
    let mut first_damage: Option<(f64, BuildingId, BuildingKind, GridPos)> = None;
    let mut damaged: HashSet<BuildingId> = HashSet::new();
    let mut first_death: Option<(f64, BuildingId, BuildingKind, GridPos)> = None;
    let mut first_entry: Option<(f64, UnitId)> = None;
    let mut core_targeted: Option<f64> = None;
    let mut core_damaged: Option<f64> = None;
    let mut defeat: Option<f64> = None;

    for _ in 0..tick_cap {
        let revision_before = map.revision();
        crate::tick::step_tick(&mut world, &mut map, SIM_STEP_SECONDS);
        simulated += f64::from(SIM_STEP_SECONDS);

        let aliens = live_alien_ids(&world, TeamId(2));
        if first_launch.is_none() && !aliens.is_empty() {
            first_launch = Some(simulated);
            // The North attacker closest to the lane center: its initial
            // fallback must be the North Gate or an adjacent segment,
            // reached through an ordinary targetless AttackMove.
            let north_attacker = aliens.iter().min_by_key(|id| {
                let entity = world.resource::<UnitIndex>().entity(**id).unwrap();
                let cell = map.world_to_cell(world.get::<SimPosition>(entity).unwrap().current);
                (
                    (cell.x - gate_cell.x).abs(),
                    (cell.y - gate_cell.y).abs(),
                    id.0,
                )
            });
            let attacker_id = *north_attacker.unwrap();
            let entity = world.resource::<UnitIndex>().entity(attacker_id).unwrap();
            let objective = world
                .get::<FallbackObjective>(entity)
                .map(|objective| objective.0)
                .unwrap_or_else(|| {
                    panic!("north attacker {attacker_id:?} has no fallback objective")
                });
            assert!(
                matches!(
                    world.get::<CombatOrder>(entity),
                    Some(CombatOrder::AttackMove { target: None, .. })
                ),
                "north attacker {attacker_id:?} must hold a targetless fallback AttackMove, got {:?}",
                world.get::<CombatOrder>(entity)
            );
            let mut allowed = HashSet::new();
            for cell in [
                gate_cell,
                GridPos::new(gate_cell.x - 1, gate_cell.y),
                GridPos::new(gate_cell.x + 1, gate_cell.y),
            ] {
                allowed.insert(ring_by_cell[&cell]);
            }
            assert!(
                allowed.contains(&objective),
                "north fallback objective {objective:?} is not the North Gate or an adjacent segment"
            );
            first_fallback = Some((simulated, attacker_id, objective));
            last_event = format!(
                "north attacker {attacker_id:?} fell back to {objective:?} at {simulated:.2} simulated s"
            );
        }

        // Ring damage and deaths, in stable id order for determinism.
        let mut ring_ids: Vec<BuildingId> = ring.keys().copied().collect();
        ring_ids.sort_unstable();
        let mut destroyed: Vec<BuildingId> = Vec::new();
        for id in &ring_ids {
            let (entity, cell, kind) = ring[id];
            if world.get::<Building>(entity).is_none() {
                destroyed.push(*id);
                continue;
            }
            if world
                .get::<Health>(entity)
                .is_some_and(|health| health.current < health.max)
            {
                damaged.insert(*id);
                if first_damage.is_none() {
                    first_damage = Some((simulated, *id, kind, cell));
                    last_event = format!(
                        "first ring damage on {kind:?} {id:?} at {cell:?}, {simulated:.2} simulated s"
                    );
                }
            }
        }
        for id in destroyed {
            let (_, cell, kind) = ring.remove(&id).unwrap();
            assert!(
                damaged.contains(&id),
                "ring segment {id:?} ({kind:?} at {cell:?}) died before any observed damage"
            );
            assert!(
                world.resource::<BuildingIndex>().entity(id).is_none(),
                "destroyed segment {id:?} must leave the building index"
            );
            assert!(
                map.revision() > revision_before,
                "segment {id:?} died without a newer map revision"
            );
            assert!(
                map.is_traversable_for(TeamId(2), cell),
                "destroyed segment {id:?} left no traversable gap at {cell:?}"
            );
            if first_death.is_none() {
                first_death = Some((simulated, id, kind, cell));
                last_event = format!(
                    "first ring death: {kind:?} {id:?} at {cell:?}, {simulated:.2} simulated s"
                );
                // A route from outside the square to a core approach now
                // exists and crosses the opened boundary cell.
                let toward = GridPos::new(
                    (core_center_cell.x - cell.x).signum(),
                    (core_center_cell.y - cell.y).signum(),
                );
                let outside = GridPos::new(cell.x - toward.x, cell.y - toward.y);
                let route = core_slots
                    .iter()
                    .find_map(|slot| map.find_path(TeamId(2), outside, *slot))
                    .unwrap_or_else(|| {
                        panic!("no Team 2 route through the {cell:?} gap to a core approach")
                    });
                assert!(
                    route.contains(&cell),
                    "the route {route:?} must cross the opened boundary {cell:?}"
                );
            }
        }

        // No alien inside the wall square before a segment falls; entry
        // on the destruction tick itself is allowed (combat precedes
        // movement in the canonical tick, and deaths were read above).
        for id in &aliens {
            let Some(entity) = world.resource::<UnitIndex>().entity(*id) else {
                continue;
            };
            let cell = map.world_to_cell(world.get::<SimPosition>(entity).unwrap().current);
            if inside_interior(cell) {
                assert!(
                    first_death.is_some(),
                    "alien {id:?} entered the interior at {cell:?} before any ring segment fell"
                );
                if first_entry.is_none() {
                    first_entry = Some((simulated, *id));
                    last_event = format!(
                        "first interior entry by {id:?} at {cell:?}, {simulated:.2} simulated s"
                    );
                }
            }
            if core_targeted.is_none()
                && matches!(
                    world.get::<CombatOrder>(entity),
                    Some(
                        CombatOrder::AttackMove {
                            target: Some(CombatTarget::Building(BuildingId(1))),
                            ..
                        } | CombatOrder::Attack {
                            target: CombatTarget::Building(BuildingId(1)),
                            ..
                        }
                    )
                )
            {
                core_targeted = Some(simulated);
                last_event = format!("first core targeting at {simulated:.2} simulated s");
            }
        }

        if core_damaged.is_none() {
            let core_entity = world.resource::<BuildingIndex>().entity(BuildingId(1));
            if let Some(health) = core_entity.and_then(|entity| world.get::<Health>(entity))
                && health.current < core_max_health
            {
                core_damaged = Some(simulated);
                last_event = format!("first core damage at {simulated:.2} simulated s");
            }
        }

        match world.resource::<MatchSession>().phase {
            MatchPhase::Playing => {}
            MatchPhase::Result(result) => {
                assert_eq!(
                    result.0,
                    TeamId(2),
                    "the breach journey must end in Team 2 victory"
                );
                defeat = Some(simulated);
                last_event = format!("Team 2 Defeat at {simulated:.2} simulated s");
                break;
            }
            phase => panic!("session must stay Playing until Result; found {phase:?}"),
        }
    }

    let Some(defeat_seconds) = defeat else {
        panic!(
            "no Defeat by the wave-40 deadline after {simulated:.2} simulated s; \
             last event: {last_event}; first_launch={first_launch:?}, \
             first_fallback={first_fallback:?}, first_damage={first_damage:?}, \
             first_death={first_death:?}, first_entry={first_entry:?}, \
             core_targeted={core_targeted:?}, core_damaged={core_damaged:?}"
        );
    };
    let launch = first_launch.expect("Defeat implies a launched wave");
    let (fallback_seconds, fallback_attacker, fallback_objective) =
        first_fallback.expect("the first launch records a fallback");
    let (damage_seconds, damage_id, damage_kind, damage_cell) =
        first_damage.expect("the ring took damage");
    let (death_seconds, death_id, death_kind, death_cell) =
        first_death.expect("a ring segment fell");
    let (entry_seconds, entry_alien) = first_entry.expect("an alien entered the interior");
    let targeted_seconds = core_targeted.expect("an alien targeted the core");
    let core_damage_seconds = core_damaged.expect("the core took damage");

    assert!(
        damage_seconds < death_seconds,
        "damage must precede the first loss"
    );
    assert!(
        death_seconds <= entry_seconds,
        "entry may share the destruction tick but never precede it"
    );
    assert!(
        death_seconds <= targeted_seconds,
        "core targeting follows the breach"
    );
    assert!(
        entry_seconds <= core_damage_seconds,
        "core damage follows entry"
    );
    assert!(core_damage_seconds < defeat_seconds);

    let rel = |seconds: f64| seconds - launch;
    eprintln!(
        "HPA1352 breach journey: first launch at {launch:.2} simulated s; \
         fallback attacker {fallback_attacker:?} -> {fallback_objective:?} at \
         +{:.2} s; first damage {damage_kind:?} {damage_id:?} at {damage_cell:?} \
         +{:.2} s; first ring death {death_kind:?} {death_id:?} at {death_cell:?} \
         +{:.2} s; first interior entry {entry_alien:?} +{:.2} s; \
         core targeted +{:.2} s; core damaged +{:.2} s; Team 2 Defeat \
         +{:.2} s ({defeat_seconds:.2} simulated s total)",
        rel(fallback_seconds),
        rel(damage_seconds),
        rel(death_seconds),
        rel(entry_seconds),
        rel(targeted_seconds),
        rel(core_damage_seconds),
        rel(defeat_seconds),
    );
}
