use std::num::NonZeroU32;

use super::*;
use crate::catalog::{MAX_BUILDERS_PER_SITE, ResourceKind, unit_spec};
use crate::combat::{CombatEvents, CombatTarget, destroy_building, destroy_unit, step_combat};
use crate::commands::{
    PlayerCommand, UnitCommand, UnitCommandKind, apply_player_command, spawn_unit,
};
use crate::economy::{
    Carry, GatherProgress, LastRouteReject, ResourceIndex, ResourceSource, ResourceStockpile,
    TeamEconomy, pick_reachable_slot_memoized, spawn_resource_source,
};
use crate::fixture::{
    MapFixture, clear_match_world, seed_survival, starting_wall_gates, starting_wall_interior,
};
use crate::heat::HeatState;
use crate::ids::IdAllocator;
use crate::movement::{SIM_STEP_SECONDS, step_movement};
use crate::research::{ResearchState, unlock_points};
use crate::session::{MatchPhase, MatchSession};
use crate::tick::step_tick;
use crate::visibility::{VisibilityMap, explored_by, refresh_visibility, visible_to};
use crate::waves::WaveState;
use bevy::math::Vec2;
use bevy::prelude::{Add, Insert, On, ResMut};

fn setup_build_test() -> (World, GridMap, Entity) {
    let mut world = World::new();
    let mut economy = TeamEconomy::default();
    economy.insert_team(
        TeamId(1),
        ResourceStockpile {
            food: 500,
            scrap: 500,
            coal: 500,
            crystals: 0,
        },
    );
    world.insert_resource(economy);
    world.insert_resource(IdAllocator::new(10, 10, 10));

    let map = GridMap::new(64, 64);
    let worker = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(10.5, 10.5),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world
        .entity_mut(worker)
        .insert((Carry::Empty, GatherProgress::default(), WorkerTask::Idle));
    (world, map, worker)
}

/// Workers currently assigned to (walking to or working at) a site, in
/// stable `UnitId` order — the live task census tests assert against.
fn assigned_builders(world: &World, building: BuildingId) -> Vec<UnitId> {
    let mut ids: Vec<UnitId> = world
        .resource::<UnitIndex>()
        .iter()
        .filter_map(|(id, entity)| match world.get::<WorkerTask>(*entity) {
            Some(WorkerTask::ToConstruction {
                building: assigned, ..
            })
            | Some(WorkerTask::Constructing {
                building: assigned, ..
            }) if *assigned == building => Some(*id),
            _ => None,
        })
        .collect();
    ids.sort_unstable();
    ids
}

/// Opts the world into runtime fog and stamps the initial reveal.
fn reveal(world: &mut World, map: &GridMap) {
    world.insert_resource(VisibilityMap::default());
    refresh_visibility(world, map);
}

#[test]
fn nearest_open_cell_visits_each_ring_row_major() {
    let map = GridMap::new(8, 8);
    let center = GridPos::new(3, 3);
    let mut excluded = std::collections::HashSet::from([center]);
    for expected in [
        GridPos::new(2, 2),
        GridPos::new(3, 2),
        GridPos::new(4, 2),
        GridPos::new(2, 3),
        GridPos::new(4, 3),
        GridPos::new(2, 4),
        GridPos::new(3, 4),
        GridPos::new(4, 4),
        GridPos::new(1, 1),
    ] {
        assert_eq!(nearest_open_cell(&map, center, &excluded), Some(expected));
        excluded.insert(expected);
    }
}

/// Placement preview (`validate_placement`, the same function the bridge's
/// `placement_preview` calls on mouse motion) is read-only: a fully valid
/// validation leaves every stockpile field untouched. Spending belongs to
/// `apply_place_building` alone.
#[test]
fn placement_validation_never_spends() {
    let (world, map, _) = setup_build_test();
    let before = world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile;
    let plan = validate_placement(
        &world,
        &map,
        TeamId(1),
        BuildingKind::Bunkhouse,
        GridPos::new(13, 10),
    );
    match plan {
        Ok(_) => {}
        Err(reason) => panic!("validation rejected: {reason:?}"),
    }
    let after = world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile;
    assert_eq!(before, after, "read-only validation moved the stockpile");
}

#[test]
fn gate_placement_routes_humans_and_replans_aliens_until_destruction() {
    let (mut world, _initial_map, builder) = setup_build_test();
    let mut map = GridMap::new(12, 8);
    let gate = GridPos::new(6, 3);
    for y in 0..map.height() {
        if y != gate.y {
            map.set_blocked(GridPos::new(gate.x, y), true);
        }
    }
    let revision_before_gate = map.revision();
    world
        .entity_mut(builder)
        .insert(SimPosition::new(Vec2::new(8.5, 3.5)));

    let alien = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(1.5, 3.5),
        UnitKind::Swarmer,
        6.0,
    );
    let move_alien = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Units(UnitCommand {
            issuer: TeamId(2),
            units: vec![UnitId(2)],
            kind: UnitCommandKind::Move {
                target: Vec2::new(10.5, 3.5),
            },
        }),
    );
    assert_eq!(move_alien.accepted_units, vec![UnitId(2)]);
    assert!(
        world
            .get::<MoveOrder>(alien)
            .unwrap()
            .waypoints
            .contains(&map.cell_center(gate)),
        "the pre-placement alien route crossed the future Gate cell"
    );

    // Reserve every free approach slot on the east side without putting
    // bodies in the builder's route. Validation must use the Gate flag in
    // its post-placement clone to find a reachable west-side builder slot.
    let reserved_slots = [GridPos::new(7, 2), GridPos::new(7, 3), GridPos::new(7, 4)];
    let reservations = reserved_slots
        .into_iter()
        .enumerate()
        .map(|(i, slot)| {
            let id = UnitId(3 + i as u32);
            let entity = spawn_unit(
                &mut world,
                id,
                TeamId(1),
                Vec2::new(9.5 + i as f32, 1.5),
                UnitKind::Worker,
                6.0,
            );
            world.entity_mut(entity).insert(MoveOrder {
                waypoints: Vec::new(),
                next: 0,
                goal: slot,
                map_revision: map.revision(),
                last_failed_replan: None,
                confine: None,
            });
            entity
        })
        .collect::<Vec<_>>();

    let placed = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Gate,
            anchor: gate,
        },
    );
    assert_eq!(placed.reject, None, "Gate placement rejected: {placed:?}");
    assert_eq!(map.revision(), revision_before_gate + 1);
    assert!(!map.is_walkable(gate), "a Gate still reserves free ground");
    assert!(map.is_traversable_for(TeamId(1), gate));
    assert!(!map.is_traversable_for(TeamId(2), gate));
    let stockpile_after_gate = world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile;

    let building = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("Gate registered");
    let WorkerTask::ToConstruction { slot, .. } = world.get::<WorkerTask>(builder).unwrap() else {
        panic!("builder was not assigned to the Gate site");
    };
    assert_eq!(slot.x, 5, "the east-side slots were all reserved");
    let builder_order = world.get::<MoveOrder>(builder).expect("builder route");
    assert!(
        builder_order.waypoints.contains(&map.cell_center(gate)),
        "the builder's post-placement route must cross the new Gate"
    );

    // A placement that overlaps the Gate rejects without spending, changing
    // its route or bumping occupancy a second time.
    let task_before_reject = world.get::<WorkerTask>(builder).unwrap().clone();
    let overlapping = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Wall,
            anchor: gate,
        },
    );
    assert_eq!(overlapping.reject, Some(RejectReason::Occupied));
    assert_eq!(world.get::<WorkerTask>(builder), Some(&task_before_reject));
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile,
        stockpile_after_gate
    );
    assert_eq!(map.revision(), revision_before_gate + 1);
    for entity in reservations {
        world.entity_mut(entity).remove::<MoveOrder>();
    }

    let failed_revision = map.revision();
    for _ in 0..200 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
        if world
            .get::<Building>(building)
            .unwrap()
            .construction
            .complete
        {
            break;
        }
    }
    assert!(
        world
            .get::<Building>(building)
            .unwrap()
            .construction
            .complete,
        "Gate builder did not finish"
    );
    let builder_position = world.get::<SimPosition>(builder).unwrap().current;
    assert!(
        map.world_to_cell(builder_position).x < gate.x,
        "the Worker did not walk through the newly placed Gate: {builder_position:?}"
    );
    let alien_position = world.get::<SimPosition>(alien).unwrap().current;
    assert_ne!(
        map.world_to_cell(alien_position),
        gate,
        "the alien followed its pre-placement route through the Gate"
    );
    assert_eq!(
        map.revision(),
        failed_revision,
        "Gate completion must not mutate occupancy a second time"
    );
    assert_eq!(
        world.get::<MoveOrder>(alien).unwrap().last_failed_replan,
        Some(failed_revision),
        "the alien's prior order remains pending at the sealed revision"
    );

    destroy_building(&mut world, &mut map, building);
    assert_eq!(map.revision(), failed_revision + 1);
    assert!(map.is_walkable(gate));
    assert!(map.is_traversable_for(TeamId(2), gate));
    let position_before_reopen = world.get::<SimPosition>(alien).unwrap().current;
    step_movement(&mut world, &map, SIM_STEP_SECONDS);
    assert!(
        world.get::<SimPosition>(alien).unwrap().current.x > position_before_reopen.x,
        "the alien did not recover its order after Gate destruction"
    );
    let recovered = world
        .get::<MoveOrder>(alien)
        .expect("alien order recovered");
    assert_eq!(recovered.map_revision, map.revision());
    assert_eq!(recovered.last_failed_replan, None);
}

/// An insufficient-resources placement rejects before ANY effect: no
/// deduction on any currency field, the builder keeps its current task
/// (the atomic spend happens before cancellation), and no building is
/// allocated.
#[test]
fn unaffordable_placement_preserves_builder_state_and_stockpile() {
    let (mut world, mut map, worker, _site) = setup_active_builder();
    let task = world.get::<WorkerTask>(worker).unwrap().clone();
    {
        let mut economy = world.resource_mut::<TeamEconomy>();
        economy.0.get_mut(&TeamId(1)).unwrap().stockpile = ResourceStockpile::default();
    }
    let building_count = world.resource::<BuildingIndex>().iter().count();

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Barracks,
            anchor: GridPos::new(20, 10),
        },
    );

    assert_eq!(result.reject, Some(RejectReason::InsufficientResources));
    assert_eq!(
        world.get::<WorkerTask>(worker),
        Some(&task),
        "rejected placement must not cancel the builder's task"
    );
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile,
        ResourceStockpile::default(),
        "rejected placement spent resources"
    );
    assert_eq!(
        world.resource::<BuildingIndex>().iter().count(),
        building_count,
        "rejected placement allocated a building"
    );
}

/// Places a Bunkhouse next to the test worker and drives the production API
/// until the worker is actively constructing it.
fn setup_active_builder() -> (World, GridMap, Entity, Entity) {
    let (mut world, mut map, worker) = setup_build_test();

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(13, 10),
        },
    );
    assert!(result.reject.is_none(), "placement rejected: {result:?}");
    let building = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("allocated building registered");

    for _ in 0..300 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
        if matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::Constructing { .. })
        ) {
            break;
        }
    }
    assert!(
        matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::Constructing {
                building: BuildingId(10),
                ..
            })
        ),
        "builder never reached Constructing"
    );
    (world, map, worker, building)
}

fn place_test_wall(world: &mut World, map: &mut GridMap, anchor: GridPos) -> BuildingId {
    let result = apply_player_command(
        world,
        map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Wall,
            anchor,
        },
    );
    assert_eq!(result.reject, None, "Wall placement rejected: {result:?}");
    *world
        .resource::<BuildingIndex>()
        .iter()
        .map(|(id, _)| id)
        .max()
        .expect("placed Wall is indexed")
}

fn make_active_site_complete_next_tick(
    world: &mut World,
    map: &GridMap,
    builder: Entity,
    building: BuildingId,
) {
    let (slot, resume) = match world.get::<WorkerTask>(builder).expect("builder task") {
        WorkerTask::ToConstruction {
            building: assigned,
            slot,
            resume,
        } if *assigned == building => (*slot, *resume),
        task => panic!("builder is not assigned to {building:?}: {task:?}"),
    };
    world.entity_mut(builder).remove::<MoveOrder>();
    world.entity_mut(builder).insert((
        SimPosition::new(map.cell_center(slot)),
        WorkerTask::Constructing { building, resume },
    ));
    let entity = world
        .resource::<BuildingIndex>()
        .entity(building)
        .expect("active site is indexed");
    world
        .get_mut::<Building>(entity)
        .unwrap()
        .construction
        .progress_seconds =
        building_spec(BuildingKind::Wall).build_seconds as f32 - SIM_STEP_SECONDS;
}

#[test]
fn completed_wall_resumes_the_nearest_reachable_old_site_after_a_freeze() {
    let (mut world, mut map, builder) = setup_build_test();
    let far = place_test_wall(&mut world, &mut map, GridPos::new(22, 10));
    let near = place_test_wall(&mut world, &mut map, GridPos::new(17, 10));
    let active = place_test_wall(&mut world, &mut map, GridPos::new(12, 10));
    // Automatic staffing never steals from an existing site, so the single
    // worker stays on the first placement until an explicit resume moves it.
    let moved = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(1)],
            building: active,
        },
    );
    assert_eq!(moved.reject, None, "resume onto the active site: {moved:?}");
    make_active_site_complete_next_tick(&mut world, &map, builder, active);

    world.insert_resource(MatchSession {
        phase: MatchPhase::Paused,
    });
    let active_entity = world.resource::<BuildingIndex>().entity(active).unwrap();
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    assert!(
        !world
            .get::<Building>(active_entity)
            .unwrap()
            .construction
            .complete
    );
    assert_eq!(
        world.get::<WorkerTask>(builder),
        Some(&WorkerTask::Constructing {
            building: active,
            resume: None
        })
    );
    assert!(
        assigned_builders(&world, near).is_empty(),
        "a frozen tick must not hand off the builder"
    );

    world.resource_mut::<MatchSession>().phase = MatchPhase::Playing;
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    assert!(
        world
            .get::<Building>(active_entity)
            .unwrap()
            .construction
            .complete
    );
    assert!(
        matches!(
            world.get::<WorkerTask>(builder),
            Some(WorkerTask::ToConstruction { building, .. }) if *building == near
        ),
        "handoff chooses the closest reachable unfinished site"
    );
    assert_eq!(assigned_builders(&world, near), vec![UnitId(1)]);
    assert!(
        assigned_builders(&world, far).is_empty(),
        "the farther old site remains unassigned"
    );
}

#[test]
fn completed_wall_skips_full_and_unreachable_sites_during_handoff() {
    let (mut world, mut map, builder) = setup_build_test();
    let full = place_test_wall(&mut world, &mut map, GridPos::new(14, 10));
    let blocked = place_test_wall(&mut world, &mut map, GridPos::new(16, 10));
    let reachable = place_test_wall(&mut world, &mut map, GridPos::new(22, 10));
    let active = place_test_wall(&mut world, &mut map, GridPos::new(12, 10));
    // Automatic staffing left the single worker on the first site; an
    // explicit resume makes it the finisher on the active site.
    let moved = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(1)],
            building: active,
        },
    );
    assert_eq!(moved.reject, None, "resume onto the active site: {moved:?}");

    // Fill the nearer site to the four-builder cap so the finisher must skip
    // it and try the farther reachable site.
    let mut second_builder = Entity::PLACEHOLDER;
    for id in 2..=5 {
        let worker = spawn_unit(
            &mut world,
            UnitId(id),
            TeamId(1),
            Vec2::new(14.5, 13.5),
            UnitKind::Worker,
            unit_spec(UnitKind::Worker).speed,
        );
        world.entity_mut(worker).insert((
            Carry::Empty,
            GatherProgress::default(),
            WorkerTask::Idle,
        ));
        let assignment = apply_player_command(
            &mut world,
            &mut map,
            PlayerCommand::ResumeConstruction {
                issuer: TeamId(1),
                workers: vec![UnitId(id)],
                building: full,
            },
        );
        assert_eq!(assignment.reject, None, "site assignment {id} rejected");
        second_builder = worker;
    }

    let blocked_entity = world.resource::<BuildingIndex>().entity(blocked).unwrap();
    let blocked_footprint = *world.get::<Footprint>(blocked_entity).unwrap();
    for cell in blocked_footprint.perimeter_cells() {
        map.set_blocked(cell, true);
    }
    make_active_site_complete_next_tick(&mut world, &map, builder, active);
    step_construction(&mut world, &map, SIM_STEP_SECONDS);

    assert!(
        matches!(
            world.get::<WorkerTask>(builder),
            Some(WorkerTask::ToConstruction { building, .. }) if *building == reachable
        ),
        "handoff skips the blocked nearer site and tries the farther site"
    );
    assert!(
        matches!(
            world.get::<WorkerTask>(second_builder),
            Some(WorkerTask::ToConstruction { building, .. }) if *building == full
        ),
        "handoff leaves a full site's builders alone"
    );
    assert_eq!(assigned_builders(&world, reachable), vec![UnitId(1)]);
    assert_eq!(
        assigned_builders(&world, full),
        vec![UnitId(2), UnitId(3), UnitId(4), UnitId(5)]
    );
    assert!(assigned_builders(&world, blocked).is_empty());
}

/// Drives movement + construction until the given worker is Constructing.
fn run_until_constructing(world: &mut World, map: &GridMap, worker: Entity) {
    for _ in 0..300 {
        step_movement(world, map, SIM_STEP_SECONDS);
        step_construction(world, map, SIM_STEP_SECONDS);
        if matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::Constructing { .. })
        ) {
            return;
        }
    }
    panic!("worker never reached Constructing");
}

#[test]
fn rejected_move_preserves_the_construction_assignment() {
    let (mut world, mut map, worker, building) = setup_active_builder();
    let old_task = world.get::<WorkerTask>(worker).unwrap().clone();
    let blocked = GridPos::new(20, 20);
    map.set_blocked(blocked, true);
    let target = map.cell_center(blocked);

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Units(UnitCommand {
            issuer: TeamId(1),
            units: vec![UnitId(1)],
            kind: UnitCommandKind::Move { target },
        }),
    );

    assert_eq!(
        result.rejected_units,
        vec![(UnitId(1), RejectReason::Unreachable)]
    );
    assert_eq!(world.get::<WorkerTask>(worker), Some(&old_task));
    assert_eq!(
        assigned_builders(&world, world.get::<Building>(building).unwrap().id),
        vec![UnitId(1)]
    );
}

#[test]
fn invalid_placement_never_charges_or_reserves() {
    let (mut world, mut map, _worker) = setup_build_test();

    // Research Centers are seeded, never placed.
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::ResearchCenter,
            anchor: GridPos::new(13, 10),
        },
    );
    assert_eq!(result.reject, Some(RejectReason::Locked));

    // Footprint out of bounds (2×2 bunkhouse at the map edge).
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(63, 63),
        },
    );
    assert_eq!(result.reject, Some(RejectReason::OutOfBounds));

    // Footprint cell blocked.
    map.set_blocked(GridPos::new(13, 10), true);
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(13, 10),
        },
    );
    assert_eq!(result.reject, Some(RejectReason::Occupied));

    // Unaffordable.
    world
        .resource_mut::<TeamEconomy>()
        .0
        .get_mut(&TeamId(1))
        .unwrap()
        .stockpile
        .scrap = 10;
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(20, 20),
        },
    );
    assert_eq!(result.reject, Some(RejectReason::InsufficientResources));

    // Validation order: a blocked AND unaffordable site rejects as
    // Occupied because walkability precedes affordability.
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(13, 10),
        },
    );
    assert_eq!(result.reject, Some(RejectReason::Occupied));

    // Nothing was charged, spawned, or allocated by any rejection.
    let state = world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile;
    assert_eq!(
        state,
        ResourceStockpile {
            food: 500,
            scrap: 10,
            coal: 500,
            crystals: 0,
        }
    );
    let mut buildings = world.query::<&Building>();
    assert_eq!(buildings.iter(&world).count(), 0);
    assert_eq!(
        world
            .get_resource::<BuildingIndex>()
            .map(|index| index.iter().count())
            .unwrap_or(0),
        0
    );
    assert_eq!(world.resource::<IdAllocator>().next_building, 10);
}

/// A Team-2 Gate would seal its own team while passing Team 1, a Team-2
/// tower never joins the Team-1-only combat pass, and the one-player
/// winter fixture has no Team-2 furnace economy — every kind the
/// catalogue marks `team1_only` rejects a non-Team-1 issuer, and the
/// unplaceable Research Center does too. Iterating `BuildingKind::ALL`
/// against the spec flag keeps this test in step with the catalogue: a
/// new tower cannot be placeable by Team 2 while remaining unfireable.
/// The research gate is maxed out so every rejection here is the team
/// gate alone.
#[test]
fn team_one_only_kinds_reject_non_team_one_issuers() {
    let (mut world, mut map, _worker) = setup_build_test();
    world.insert_resource(ResearchState {
        points: f64::from(unlock_points(100)),
    });
    spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(30.5, 30.5),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );

    for kind in BuildingKind::ALL {
        let result = apply_player_command(
            &mut world,
            &mut map,
            PlayerCommand::PlaceBuilding {
                issuer: TeamId(2),
                kind,
                anchor: GridPos::new(32, 30),
            },
        );
        if kind == BuildingKind::ResearchCenter || building_spec(kind).team1_only {
            assert_eq!(result.reject, Some(RejectReason::Locked), "{kind:?}");
        } else {
            assert_ne!(
                result.reject,
                Some(RejectReason::Locked),
                "{kind:?} hit the team gate despite a placeable spec"
            );
        }
    }
}

#[test]
fn accepted_bunkhouse_deducts_fifty_scrap_and_blocks_four_cells() {
    let (mut world, mut map, worker) = setup_build_test();
    let anchor = GridPos::new(13, 10);

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor,
        },
    );

    assert_eq!(result.reject, None);

    let state = &world.resource::<TeamEconomy>().0[&TeamId(1)];
    assert_eq!(state.stockpile.scrap, 450);
    assert_eq!(state.stockpile.food, 500);
    assert_eq!(state.stockpile.coal, 500);

    let footprint = Footprint::new(anchor, 2, 2);
    for cell in footprint.cells() {
        assert!(!map.is_walkable(cell), "footprint cell {cell:?} unblocked");
    }

    let building_entity = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("building registered");
    let building = world.get::<Building>(building_entity).unwrap();
    assert_eq!(building.id, BuildingId(10));
    assert_eq!(building.team, TeamId(1));
    assert_eq!(building.kind, BuildingKind::Bunkhouse);
    assert!(!building.construction.complete);
    assert_eq!(world.get::<Footprint>(building_entity), Some(&footprint));

    // The builder is tasked to an immediate-perimeter slot with a route.
    let task = world.get::<WorkerTask>(worker).unwrap();
    let WorkerTask::ToConstruction {
        building: id, slot, ..
    } = task
    else {
        panic!("expected ToConstruction, got {task:?}");
    };
    assert_eq!(*id, BuildingId(10));
    assert!(footprint.is_immediately_adjacent(*slot));
    let order = world.get::<MoveOrder>(worker).expect("route installed");
    assert_eq!(order.goal, *slot);
    assert_eq!(
        order.waypoints.last().copied(),
        Some(map.cell_center(*slot))
    );
}

/// Every combat building — the Gun Turret and both research towers — gets
/// its `AttackCooldown` from construction completion, never earlier. The
/// generalized grant keys on the catalogue combat spec, not the kind.
#[test]
fn combat_buildings_get_attack_cooldown_only_when_construction_completes() {
    for (kind, build_seconds) in [
        (BuildingKind::GunTurret, 25.0),
        (BuildingKind::FlameTower, 25.0),
        (BuildingKind::CrystalLance, 30.0),
    ] {
        let (mut world, mut map, worker) = setup_build_test();
        // Enough research to open every gate; the Gun Turret needs none.
        world.insert_resource(ResearchState {
            points: f64::from(unlock_points(100)),
        });
        world
            .resource_mut::<TeamEconomy>()
            .0
            .get_mut(&TeamId(1))
            .unwrap()
            .stockpile
            .crystals = 40;
        let result = apply_player_command(
            &mut world,
            &mut map,
            PlayerCommand::PlaceBuilding {
                issuer: TeamId(1),
                kind,
                anchor: GridPos::new(13, 10),
            },
        );
        assert_eq!(result.reject, None, "{kind:?} placement rejected");

        let entity = world
            .resource::<BuildingIndex>()
            .entity(BuildingId(10))
            .expect("tower site is indexed");
        assert!(world.get::<AttackCooldown>(entity).is_none());
        assert!(!world.get::<Building>(entity).unwrap().construction.complete);

        world.entity_mut(worker).insert(WorkerTask::Constructing {
            building: BuildingId(10),
            resume: None,
        });
        step_construction(&mut world, &map, build_seconds);

        assert!(
            world.get::<Building>(entity).unwrap().construction.complete,
            "{kind:?} never completed"
        );
        assert_eq!(
            world.get::<AttackCooldown>(entity),
            Some(&AttackCooldown::default()),
            "{kind:?} cooldown"
        );
    }
}

/// The research gate is shared by preview and applied placement: below
/// each derived threshold both towers reject `Locked` through
/// `validate_placement` and `apply_place_building` alike — before any
/// spend, allocation, or builder retask.
#[test]
fn locked_towers_reject_through_preview_and_apply_without_spending() {
    let (mut world, mut map, worker) = setup_build_test();
    let task = world.get::<WorkerTask>(worker).unwrap().clone();
    let stockpile_before = world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile;

    // Just under the 25% threshold the Flame Tower stays locked; the same
    // gate answers the mouse-motion preview and the committed command.
    world.insert_resource(ResearchState {
        points: f64::from(unlock_points(25)) - 0.5,
    });
    let preview = validate_placement(
        &world,
        &map,
        TeamId(1),
        BuildingKind::FlameTower,
        GridPos::new(13, 10),
    );
    assert_eq!(preview.err(), Some(RejectReason::Locked));
    let applied = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::FlameTower,
            anchor: GridPos::new(13, 10),
        },
    );
    assert_eq!(applied.reject, Some(RejectReason::Locked));

    // Exactly at 25% the Flame Tower opens but the Crystal Lance (50%)
    // stays locked through the same shared gate.
    world.resource_mut::<ResearchState>().points = f64::from(unlock_points(25));
    let preview = validate_placement(
        &world,
        &map,
        TeamId(1),
        BuildingKind::CrystalLance,
        GridPos::new(13, 10),
    );
    assert_eq!(preview.err(), Some(RejectReason::Locked));
    let applied = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::CrystalLance,
            anchor: GridPos::new(13, 10),
        },
    );
    assert_eq!(applied.reject, Some(RejectReason::Locked));

    // Every rejection left the world untouched.
    assert_eq!(
        world.get::<WorkerTask>(worker),
        Some(&task),
        "a Locked reject must not retask the builder"
    );
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile,
        stockpile_before,
        "a Locked reject spent resources"
    );
    assert_eq!(
        world
            .get_resource::<BuildingIndex>()
            .map(|index| index.iter().count())
            .unwrap_or(0),
        0,
        "a Locked reject allocated a building"
    );
    assert_eq!(world.resource::<IdAllocator>().next_building, 10);
}

/// At their derived thresholds placement accepts and charges the locked
/// catalogue costs — 120 Scrap + 60 Coal for the Flame Tower, 150 Scrap +
/// 40 Crystals for the Crystal Lance — through the same gate the preview
/// passed.
#[test]
fn unlocked_towers_place_and_charge_their_catalogue_costs() {
    let (mut world, mut map, _worker) = setup_build_test();
    world.insert_resource(ResearchState {
        points: f64::from(unlock_points(50)),
    });
    world
        .resource_mut::<TeamEconomy>()
        .0
        .get_mut(&TeamId(1))
        .unwrap()
        .stockpile
        .crystals = 40;

    let flame = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::FlameTower,
            anchor: GridPos::new(13, 10),
        },
    );
    assert_eq!(flame.reject, None, "Flame Tower rejected: {flame:?}");
    let stockpile = world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile;
    assert_eq!(
        stockpile,
        ResourceStockpile {
            food: 500,
            scrap: 380,
            coal: 440,
            crystals: 40,
        },
        "the Flame Tower must charge 120 Scrap + 60 Coal"
    );
    let flame_entity = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("Flame Tower site is indexed");
    assert_eq!(
        world.get::<Building>(flame_entity).unwrap().kind,
        BuildingKind::FlameTower
    );
    assert!(world.get::<AttackCooldown>(flame_entity).is_none());

    let second = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(17.5, 10.5),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world
        .entity_mut(second)
        .insert((Carry::Empty, GatherProgress::default(), WorkerTask::Idle));
    let lance = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::CrystalLance,
            anchor: GridPos::new(20, 10),
        },
    );
    assert_eq!(lance.reject, None, "Crystal Lance rejected: {lance:?}");
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile,
        ResourceStockpile {
            food: 500,
            scrap: 230,
            coal: 440,
            crystals: 0,
        },
        "the Crystal Lance must charge 150 Scrap + 40 Crystals"
    );
    let lance_entity = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(11))
        .expect("Crystal Lance site is indexed");
    assert_eq!(
        world.get::<Building>(lance_entity).unwrap().kind,
        BuildingKind::CrystalLance
    );
}

/// Completion grants real attack capability through the shared combat
/// pass: a Flame Tower placed under the 25% unlock and built through the
/// construction step finishes with a ready `AttackCooldown` and damages a
/// Swarmer inside its short range on the next combat tick — counter bonus
/// included.
#[test]
fn completed_flame_tower_gains_cooldown_and_fires_on_swarmers() {
    let (mut world, mut map, worker) = setup_build_test();
    world.insert_resource(ResearchState {
        points: f64::from(unlock_points(25)),
    });
    let placed = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::FlameTower,
            anchor: GridPos::new(13, 10),
        },
    );
    assert_eq!(placed.reject, None, "unlocked tower rejected: {placed:?}");
    let entity = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("tower site is indexed");

    world.entity_mut(worker).insert(WorkerTask::Constructing {
        building: BuildingId(10),
        resume: None,
    });
    step_construction(&mut world, &map, 25.0);
    assert!(world.get::<Building>(entity).unwrap().construction.complete);
    assert_eq!(
        world.get::<AttackCooldown>(entity),
        Some(&AttackCooldown::default())
    );

    // A Swarmer inside the 3-cell range takes counter-boosted damage
    // through the shared tower pass — no order or route involved.
    let swarmer = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(15.5, 11.5),
        UnitKind::Swarmer,
        unit_spec(UnitKind::Swarmer).speed,
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        world.get::<Health>(swarmer).unwrap().current,
        40 - 30,
        "20 base + 10 Swarmer counter must land"
    );
}

/// Resume appends a second builder: the first keeps its assignment, the two
/// take distinct perimeter slots, and progress advances additively.
#[test]
fn resume_appends_a_second_builder_without_evicting_the_first() {
    let (mut world, mut map, first, building) = setup_active_builder();
    let building_id = world.get::<Building>(building).unwrap().id;
    assert_eq!(assigned_builders(&world, building_id), vec![UnitId(1)]);

    let second = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(2.5, 2.5),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world
        .entity_mut(second)
        .insert((Carry::Empty, GatherProgress::default(), WorkerTask::Idle));

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(2)],
            building: building_id,
        },
    );
    assert_eq!(result.reject, None, "append rejected: {result:?}");
    assert!(
        matches!(
            world.get::<WorkerTask>(first),
            Some(WorkerTask::Constructing { .. })
        ),
        "the existing builder must keep working"
    );
    assert_eq!(
        assigned_builders(&world, building_id),
        vec![UnitId(1), UnitId(2)]
    );
    let first_cell = map.world_to_cell(world.get::<SimPosition>(first).unwrap().current);
    let WorkerTask::ToConstruction { slot, .. } = world.get::<WorkerTask>(second).unwrap() else {
        panic!("second builder must be tasked to the site");
    };
    assert_ne!(
        first_cell, *slot,
        "the appended builder takes a distinct perimeter slot"
    );

    run_until_constructing(&mut world, &map, second);

    let start = world
        .get::<Building>(building)
        .unwrap()
        .construction
        .progress_seconds;
    for _ in 0..20 {
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
    }
    let end = world
        .get::<Building>(building)
        .unwrap()
        .construction
        .progress_seconds;
    let expected = 20.0 * SIM_STEP_SECONDS * 2.0;
    assert!(
        (end - start - expected).abs() < 1e-3,
        "progress advanced {start} → {end}, expected two builders' {expected}"
    );
}

/// Full capacity without a free approach slot rejects the append and leaves
/// the existing builder untouched — the single-worker command never evicts.
#[test]
fn resume_rejects_a_full_site_without_evicting_the_builder() {
    let (mut world, mut map, worker) = setup_build_test();
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(13, 10),
        },
    );
    assert_eq!(result.reject, None);
    let building = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("building registered");
    let building_id = world.get::<Building>(building).unwrap().id;
    let footprint = Footprint::new(GridPos::new(13, 10), 2, 2);

    // Builder 1 is still en route; its order claims the site's only free
    // approach slot once every other perimeter cell is blocked.
    let claimed = world
        .get::<MoveOrder>(worker)
        .expect("route installed")
        .goal;
    assert!(footprint.is_immediately_adjacent(claimed));
    for cell in footprint.perimeter_cells() {
        if cell != claimed {
            map.set_blocked(cell, true);
        }
    }

    let second = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(9.5, 9.5),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world
        .entity_mut(second)
        .insert((Carry::Empty, GatherProgress::default(), WorkerTask::Idle));

    let before_task = world.get::<WorkerTask>(worker).unwrap().clone();
    let before_route = world.get::<MoveOrder>(worker).unwrap().clone();
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(2)],
            building: building_id,
        },
    );

    assert_eq!(
        result.rejected_units,
        vec![(UnitId(2), RejectReason::Crowded)],
        "a full site rejects the candidate per unit"
    );
    assert_eq!(result.reject, None, "the target itself was valid");
    assert_eq!(
        world.get::<WorkerTask>(worker),
        Some(&before_task),
        "the existing builder keeps its task"
    );
    assert_eq!(
        world.get::<MoveOrder>(worker),
        Some(&before_route),
        "the existing builder keeps its route"
    );
    assert_eq!(world.get::<WorkerTask>(second), Some(&WorkerTask::Idle));
    assert!(world.get::<MoveOrder>(second).is_none());
}

#[test]
fn resume_keeps_accumulated_progress() {
    let (mut world, mut map, worker, building) = setup_active_builder();
    let building_id = world.get::<Building>(building).unwrap().id;
    // setup_active_builder's arrival tick already advanced one step.
    let baseline = world
        .get::<Building>(building)
        .unwrap()
        .construction
        .progress_seconds;

    for _ in 0..60 {
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
    }
    let accumulated = world
        .get::<Building>(building)
        .unwrap()
        .construction
        .progress_seconds;
    assert!((accumulated - baseline - 60.0 * SIM_STEP_SECONDS).abs() < 1e-3);

    // An accepted move pauses the work immediately.
    let target = map.cell_center(GridPos::new(2, 2));
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Units(UnitCommand {
            issuer: TeamId(1),
            units: vec![UnitId(1)],
            kind: UnitCommandKind::Move { target },
        }),
    );
    assert_eq!(result.accepted_units, vec![UnitId(1)]);
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    assert!(assigned_builders(&world, building_id).is_empty());

    // Walk the builder away before resuming so the resume has to route
    // back to the site.
    for _ in 0..10 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
    }

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(1)],
            building: building_id,
        },
    );
    assert_eq!(result.reject, None);

    run_until_constructing(&mut world, &map, worker);
    // The arrival tick already advanced one step; 59 more completes the
    // same 60-tick batch as before the pause.
    for _ in 0..59 {
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
    }

    let resumed = world
        .get::<Building>(building)
        .unwrap()
        .construction
        .progress_seconds;
    assert!(
        (resumed - baseline - 120.0 * SIM_STEP_SECONDS).abs() < 1e-3,
        "progress was {resumed}, expected the baseline plus 120 ticks' worth"
    );
    assert!(
        !world
            .get::<Building>(building)
            .unwrap()
            .construction
            .complete
    );
}

/// A site advances by `seconds × min(arrived builders, MAX_BUILDERS_PER_SITE)`.
/// Walking builders reserve capacity but contribute no progress, and an
/// unstaffed site stands still.
#[test]
fn construction_progress_scales_with_arrived_builders_up_to_the_cap() {
    for arrived in [0_usize, 1, 2, 4, 5] {
        let (mut world, map, _) = setup_build_test();
        let footprint = Footprint::new(GridPos::new(13, 10), 2, 2);
        let site = world
            .spawn((
                Building {
                    id: BuildingId(10),
                    team: TeamId(1),
                    kind: BuildingKind::Bunkhouse,
                    construction: ConstructionState {
                        progress_seconds: 0.0,
                        complete: false,
                    },
                },
                footprint,
            ))
            .id();
        world
            .get_resource_or_insert_with(BuildingIndex::default)
            .insert(BuildingId(10), site);
        let perimeter = footprint.perimeter_cells();
        for (index, cell) in perimeter.iter().take(arrived).enumerate() {
            let worker = spawn_unit(
                &mut world,
                UnitId(20 + index as u32),
                TeamId(1),
                map.cell_center(*cell),
                UnitKind::Worker,
                unit_spec(UnitKind::Worker).speed,
            );
            world.entity_mut(worker).insert((
                Carry::Empty,
                GatherProgress::default(),
                WorkerTask::Constructing {
                    building: BuildingId(10),
                    resume: None,
                },
            ));
        }
        // Still walking to a distant slot: assigned, but not working.
        let walker = spawn_unit(
            &mut world,
            UnitId(40),
            TeamId(1),
            Vec2::new(2.5, 2.5),
            UnitKind::Worker,
            unit_spec(UnitKind::Worker).speed,
        );
        world.entity_mut(walker).insert((
            Carry::Empty,
            GatherProgress::default(),
            WorkerTask::ToConstruction {
                building: BuildingId(10),
                slot: perimeter[perimeter.len() - 1],
                resume: None,
            },
        ));

        step_construction(&mut world, &map, SIM_STEP_SECONDS);

        let state = world.get::<Building>(site).unwrap().construction;
        let expected = SIM_STEP_SECONDS * arrived.min(MAX_BUILDERS_PER_SITE) as f32;
        assert!(
            (state.progress_seconds - expected).abs() < 1e-4,
            "arrived={arrived}: progress {} != {expected}",
            state.progress_seconds
        );
        assert!(!state.complete);
    }
}

/// En-route workers reserve capacity: four may be assigned, a fifth resume
/// rejects `Crowded`, and every assigned worker gets a distinct slot.
#[test]
fn construction_capacity_counts_en_route_workers_and_uses_distinct_slots() {
    let (mut world, mut map, _) = setup_build_test();
    let placed = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(13, 10),
        },
    );
    assert_eq!(placed.reject, None, "placement rejected: {placed:?}");
    let building = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("site registered");
    let building_id = world.get::<Building>(building).unwrap().id;

    for id in 2..=4 {
        let worker = spawn_unit(
            &mut world,
            UnitId(id),
            TeamId(1),
            Vec2::new(8.5 + id as f32, 8.5),
            UnitKind::Worker,
            unit_spec(UnitKind::Worker).speed,
        );
        world.entity_mut(worker).insert((
            Carry::Empty,
            GatherProgress::default(),
            WorkerTask::Idle,
        ));
        let assignment = apply_player_command(
            &mut world,
            &mut map,
            PlayerCommand::ResumeConstruction {
                issuer: TeamId(1),
                workers: vec![UnitId(id)],
                building: building_id,
            },
        );
        assert_eq!(assignment.reject, None, "builder {id} append rejected");
    }
    assert_eq!(
        assigned_builders(&world, building_id),
        vec![UnitId(1), UnitId(2), UnitId(3), UnitId(4)],
        "four en-route/working builders fill the site"
    );

    let fifth = spawn_unit(
        &mut world,
        UnitId(5),
        TeamId(1),
        Vec2::new(9.5, 9.5),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world
        .entity_mut(fifth)
        .insert((Carry::Empty, GatherProgress::default(), WorkerTask::Idle));
    let overflow = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(5)],
            building: building_id,
        },
    );
    assert_eq!(
        overflow.rejected_units,
        vec![(UnitId(5), RejectReason::Crowded)],
        "a full site rejects the overflow candidate per unit"
    );
    assert_eq!(overflow.reject, None);
    assert_eq!(world.get::<WorkerTask>(fifth), Some(&WorkerTask::Idle));

    let mut slots: Vec<GridPos> = world
        .resource::<UnitIndex>()
        .iter()
        .filter_map(|(_, entity)| match world.get::<WorkerTask>(*entity) {
            Some(WorkerTask::ToConstruction { building, slot, .. }) if *building == building_id => {
                Some(*slot)
            }
            _ => None,
        })
        .collect();
    let assigned = slots.len();
    slots.sort_by_key(|cell| (cell.y, cell.x));
    slots.dedup();
    assert_eq!(assigned, 4);
    assert_eq!(
        slots.len(),
        assigned,
        "every builder claims a distinct slot"
    );
}

/// One batch command reports every candidate independently: duplicates
/// collapse, the result is sorted by `UnitId`, already-assigned workers are
/// accepted no-ops, and foreign/non-worker/unknown ids keep their existing
/// codes without aborting the valid candidates.
#[test]
fn resume_batch_deduplicates_sorts_and_reports_each_worker() {
    let (mut world, mut map, worker, building) = setup_active_builder();
    let building_id = world.get::<Building>(building).unwrap().id;
    spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(8.5, 8.5),
        UnitKind::Guard,
        6.0,
    );
    spawn_unit(
        &mut world,
        UnitId(3),
        TeamId(2),
        Vec2::new(8.5, 9.5),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    let idle = spawn_test_worker(&mut world, 4, Vec2::new(11.5, 8.5), WorkerTask::Idle);
    let active_before = world.get::<WorkerTask>(worker).unwrap().clone();

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![
                UnitId(3),
                UnitId(4),
                UnitId(4),
                UnitId(2),
                UnitId(1),
                UnitId(999),
            ],
            building: building_id,
        },
    );

    assert_eq!(result.reject, None, "the target itself is valid");
    assert_eq!(
        result.accepted_units,
        vec![UnitId(1), UnitId(4)],
        "accepted units are deduplicated and sorted"
    );
    assert_eq!(
        result.rejected_units,
        vec![
            (UnitId(2), RejectReason::NotWorker),
            (UnitId(3), RejectReason::NotOwned),
            (UnitId(999), RejectReason::UnknownUnit),
        ],
        "per-unit rejects keep Gather's batch codes in sorted order"
    );
    assert_eq!(
        world.get::<WorkerTask>(worker),
        Some(&active_before),
        "the already-assigned worker is a no-op, never re-routed"
    );
    assert_eq!(
        assigned_builders(&world, building_id),
        vec![UnitId(1), UnitId(4)]
    );
    assert!(
        matches!(
            world.get::<WorkerTask>(idle),
            Some(WorkerTask::ToConstruction {
                building,
                ..
            }) if *building == building_id
        ),
        "the idle candidate transfers to the target"
    );
}

/// A batch stops assigning at the four-builder cap: the lowest ids transfer
/// first, the next candidate is `Crowded` and keeps its old site, and the
/// worker already on the target stays an accepted no-op with its exact task
/// and slot. No current builder is evicted.
#[test]
fn resume_batch_partially_fills_capacity_without_evicting() {
    let (mut world, mut map, _) = setup_build_test();
    for (id, x, y) in [(2, 11.5, 9.5), (3, 12.5, 10.5), (4, 12.5, 9.5)] {
        spawn_test_worker(&mut world, id, Vec2::new(x, y), WorkerTask::Idle);
    }
    let far = spawn_test_worker(&mut world, 5, Vec2::new(32.5, 30.5), WorkerTask::Idle);
    let occupied = place_test_wall(&mut world, &mut map, GridPos::new(13, 10));
    let target = place_test_wall(&mut world, &mut map, GridPos::new(30, 30));
    assert_eq!(
        assigned_builders(&world, occupied),
        vec![UnitId(1), UnitId(2), UnitId(3), UnitId(4)]
    );
    assert_eq!(
        assigned_builders(&world, target),
        vec![UnitId(5)],
        "only the idle worker staffs the second site"
    );
    let noop_task = world.get::<WorkerTask>(far).unwrap().clone();
    let crowded = world.resource::<UnitIndex>().entity(UnitId(4)).unwrap();
    let crowded_task = world.get::<WorkerTask>(crowded).unwrap().clone();
    let crowded_order = world.get::<MoveOrder>(crowded).cloned();

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![
                UnitId(4),
                UnitId(3),
                UnitId(2),
                UnitId(1),
                UnitId(5),
                UnitId(1),
            ],
            building: target,
        },
    );

    assert_eq!(result.reject, None);
    assert_eq!(
        result.accepted_units,
        vec![UnitId(1), UnitId(2), UnitId(3), UnitId(5)],
        "the batch fills the free slots in UnitId order"
    );
    assert_eq!(
        result.rejected_units,
        vec![(UnitId(4), RejectReason::Crowded)],
        "the next candidate is rejected once the site is full"
    );
    assert_eq!(
        assigned_builders(&world, target),
        vec![UnitId(1), UnitId(2), UnitId(3), UnitId(5)]
    );
    assert_eq!(
        world.get::<WorkerTask>(crowded),
        Some(&crowded_task),
        "the crowded candidate keeps its old site's task"
    );
    let crowded_order_after = world.get::<MoveOrder>(crowded);
    match (crowded_order.as_ref(), crowded_order_after) {
        (None, None) => {}
        (Some(before), Some(after)) => {
            assert_eq!(after.goal, before.goal);
            assert_eq!(after.next, before.next);
            assert_eq!(after.waypoints, before.waypoints);
            assert_eq!(after.map_revision, before.map_revision);
        }
        _ => panic!("the crowded candidate's route changed on rejection"),
    }
    assert_eq!(
        world.get::<WorkerTask>(far),
        Some(&noop_task),
        "the same-site worker is an accepted no-op"
    );
    assert_eq!(assigned_builders(&world, occupied), vec![UnitId(4)]);

    let mut slots: Vec<GridPos> = world
        .resource::<UnitIndex>()
        .iter()
        .filter_map(|(_, entity)| match world.get::<WorkerTask>(*entity) {
            Some(WorkerTask::ToConstruction { building, slot, .. }) if *building == target => {
                Some(*slot)
            }
            _ => None,
        })
        .collect();
    let assigned = slots.len();
    slots.sort_by_key(|cell| (cell.y, cell.x));
    slots.dedup();
    assert_eq!(assigned, 4);
    assert_eq!(slots.len(), assigned, "batch builders claim distinct slots");
}

/// The unchecked-id assignment wrapper still enforces the site's ownership,
/// incompleteness and existence for callers that start from a raw id
/// (placement staffing, displacement fallback, release), leaving the worker
/// untouched on each reject.
#[test]
fn unchecked_assignment_wrapper_still_rejects_stale_sites() {
    let (mut world, mut map, worker) = setup_build_test();
    let _occupied = place_test_wall(&mut world, &mut map, GridPos::new(13, 10));
    let task_before = world.get::<WorkerTask>(worker).unwrap().clone();
    let order_before = world
        .get::<MoveOrder>(worker)
        .map(|order| (order.goal, order.next, order.waypoints.clone()));
    let mut used = seed_assignment_reservations(&world, &map, TeamId(1), &[]);
    let mut census = BuilderCensus::new(&mut world);

    let enemy = world
        .spawn((
            Building {
                id: BuildingId(11),
                team: TeamId(2),
                kind: BuildingKind::Wall,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete: false,
                },
            },
            Footprint::new(GridPos::new(20, 20), 1, 1),
        ))
        .id();
    world
        .resource_mut::<BuildingIndex>()
        .insert(BuildingId(11), enemy);
    assert_eq!(
        assign_builder(
            &mut world,
            &map,
            worker,
            BuildingId(11),
            None,
            &mut used,
            &mut census,
        ),
        Err(RejectReason::NotOwned)
    );

    let complete = world
        .spawn((
            Building {
                id: BuildingId(12),
                team: TeamId(1),
                kind: BuildingKind::Wall,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete: true,
                },
            },
            Footprint::new(GridPos::new(22, 20), 1, 1),
        ))
        .id();
    world
        .resource_mut::<BuildingIndex>()
        .insert(BuildingId(12), complete);
    assert_eq!(
        assign_builder(
            &mut world,
            &map,
            worker,
            BuildingId(12),
            None,
            &mut used,
            &mut census,
        ),
        Err(RejectReason::Locked)
    );
    assert_eq!(
        assign_builder(
            &mut world,
            &map,
            worker,
            BuildingId(999),
            None,
            &mut used,
            &mut census,
        ),
        Err(RejectReason::BuildingMissing)
    );
    assert_eq!(world.get::<WorkerTask>(worker), Some(&task_before));
    assert_eq!(
        world.get::<MoveOrder>(worker).map(|order| (
            order.goal,
            order.next,
            order.waypoints.clone()
        )),
        order_before
    );
}

/// A batch target resolved once is self-contained: the shared assignment body
/// needs no site lookup, ownership/completion read or footprint re-read, so a
/// command validates its target exactly once and the unchecked wrapper remains
/// the only stale-id guard.
#[test]
fn validated_site_assignment_uses_the_resolved_snapshot_without_rechecking() {
    let (mut world, mut map, _worker) = setup_build_test();
    let site = place_test_wall(&mut world, &mut map, GridPos::new(20, 10));
    let candidate = spawn_test_worker(&mut world, 2, Vec2::new(15.5, 10.5), WorkerTask::Idle);
    let validated = validate_resume_target(&world, TeamId(1), site).expect("site validated");

    let entity = world.resource::<BuildingIndex>().entity(site).unwrap();
    world.entity_mut(entity).remove::<Footprint>();
    let mut used = seed_assignment_reservations(&world, &map, TeamId(1), &[]);
    let mut census = BuilderCensus::new(&mut world);
    assert_eq!(
        assign_builder(
            &mut world,
            &map,
            candidate,
            site,
            None,
            &mut used,
            &mut census,
        ),
        Err(RejectReason::BuildingMissing),
        "the unchecked wrapper re-resolves the site and rejects missing metadata"
    );
    assert_eq!(world.get::<WorkerTask>(candidate), Some(&WorkerTask::Idle));
    assert_eq!(
        assign_builder_at_site(
            &mut world,
            &map,
            candidate,
            validated,
            None,
            &mut used,
            &mut census,
        ),
        Ok(()),
        "the prevalidated snapshot assigns without touching the site entity again"
    );
    assert!(matches!(
        world.get::<WorkerTask>(candidate),
        Some(WorkerTask::ToConstruction { building, .. }) if *building == site
    ));
}

/// An explicit construction-to-construction transfer keeps the remembered
/// gathering source and `Carry`; an unreachable candidate is rejected with
/// `Unreachable` and keeps its task, carry and empty order untouched.
#[test]
fn resume_batch_keeps_gathering_intent_and_carry_and_rejects_unreachable() {
    let (mut world, mut map, worker) = setup_build_test();
    world.entity_mut(worker).insert((
        WorkerTask::Gathering {
            source: ResourceId(7),
        },
        Carry::Holding {
            kind: ResourceKind::Scrap,
            amount: NonZeroU32::new(3).unwrap(),
        },
    ));
    let occupied = place_test_wall(&mut world, &mut map, GridPos::new(20, 10));
    assert!(
        matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::ToConstruction {
                building,
                resume: Some(ResourceId(7)),
                ..
            }) if *building == occupied
        ),
        "automatic staffing remembers the gathering source: {:?}",
        world.get::<WorkerTask>(worker)
    );

    let pocket_cell = GridPos::new(27, 27);
    for dx in -1..=1 {
        for dy in -1..=1 {
            if dx != 0 || dy != 0 {
                map.set_blocked(GridPos::new(pocket_cell.x + dx, pocket_cell.y + dy), true);
            }
        }
    }
    let sealed = spawn_test_worker(
        &mut world,
        2,
        map.cell_center(pocket_cell),
        WorkerTask::Gathering {
            source: ResourceId(9),
        },
    );
    world.entity_mut(sealed).insert(Carry::Holding {
        kind: ResourceKind::Food,
        amount: NonZeroU32::new(5).unwrap(),
    });
    let sealed_task = world.get::<WorkerTask>(sealed).unwrap().clone();
    let sealed_carry = world.get::<Carry>(sealed).unwrap().clone();
    let target = place_test_wall(&mut world, &mut map, GridPos::new(30, 10));
    assert!(
        assigned_builders(&world, target).is_empty(),
        "the sealed gatherer is never staffed onto the target"
    );

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(2), UnitId(1)],
            building: target,
        },
    );

    assert_eq!(result.reject, None);
    assert_eq!(result.accepted_units, vec![UnitId(1)]);
    assert_eq!(
        result.rejected_units,
        vec![(UnitId(2), RejectReason::Unreachable)]
    );
    assert!(
        matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::ToConstruction {
                building,
                resume: Some(ResourceId(7)),
                ..
            }) if *building == target
        ),
        "the transfer keeps the remembered gathering source: {:?}",
        world.get::<WorkerTask>(worker)
    );
    assert_eq!(
        world.get::<Carry>(worker),
        Some(&Carry::Holding {
            kind: ResourceKind::Scrap,
            amount: NonZeroU32::new(3).unwrap(),
        }),
        "the transfer never touches Carry"
    );
    assert!(assigned_builders(&world, occupied).is_empty());
    assert_eq!(world.get::<WorkerTask>(sealed), Some(&sealed_task));
    assert_eq!(world.get::<Carry>(sealed), Some(&sealed_carry));
    assert!(world.get::<MoveOrder>(sealed).is_none());
}

/// A failed candidate's own claim is restored before the next candidate is
/// considered: its goal was the target's only free approach cell, so the
/// following worker must see it reserved and reject `Crowded` instead of
/// double-booking the slot the batch never actually freed.
#[test]
fn resume_batch_restores_a_rejected_candidates_claim_before_the_next() {
    let (mut world, mut map, worker) = setup_build_test();
    let seal = |map: &mut GridMap, cell: GridPos| {
        for dx in -1..=1 {
            for dy in -1..=1 {
                if dx != 0 || dy != 0 {
                    map.set_blocked(GridPos::new(cell.x + dx, cell.y + dy), true);
                }
            }
        }
    };
    let worker_pocket = GridPos::new(5, 5);
    seal(&mut map, worker_pocket);
    world
        .entity_mut(worker)
        .insert(SimPosition::new(map.cell_center(worker_pocket)));

    let anchor = GridPos::new(30, 30);
    let only_slot = GridPos::new(29, 30);
    for cell in Footprint::new(anchor, 1, 1).perimeter_cells() {
        if cell != only_slot {
            map.set_blocked(cell, true);
        }
    }
    let target = place_test_wall(&mut world, &mut map, anchor);
    assert!(
        assigned_builders(&world, target).is_empty(),
        "the sealed worker never staffs the target"
    );

    let claimant_pocket = GridPos::new(10, 20);
    seal(&mut map, claimant_pocket);
    let claimant = spawn_test_worker(
        &mut world,
        2,
        map.cell_center(claimant_pocket),
        WorkerTask::Idle,
    );
    world.entity_mut(claimant).insert(MoveOrder {
        waypoints: Vec::new(),
        next: 0,
        goal: only_slot,
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });
    let next = spawn_test_worker(&mut world, 3, Vec2::new(35.5, 35.5), WorkerTask::Idle);

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(2), UnitId(3)],
            building: target,
        },
    );

    assert_eq!(result.reject, None);
    assert_eq!(
        result.rejected_units,
        vec![
            (UnitId(2), RejectReason::Unreachable),
            (UnitId(3), RejectReason::Crowded),
        ],
        "the failed candidate's restored claim blocks the next candidate"
    );
    assert_eq!(
        world.get::<MoveOrder>(claimant).unwrap().goal,
        only_slot,
        "the failed candidate keeps its goal reservation"
    );
    assert_eq!(world.get::<WorkerTask>(next), Some(&WorkerTask::Idle));
    assert!(world.get::<MoveOrder>(next).is_none());
}

/// Completion releases every worker referencing the site — including one
/// still en route — in stable `UnitId` order, so the lower id wins the next
/// site's only free slot and the walking worker falls back to idle.
#[test]
fn completion_releases_en_route_builders_in_unit_id_order() {
    let (mut world, mut map, builder) = setup_build_test();
    let active = place_test_wall(&mut world, &mut map, GridPos::new(12, 10));
    let next = place_test_wall(&mut world, &mut map, GridPos::new(22, 10));
    let active_footprint = *world
        .get::<Footprint>(world.resource::<BuildingIndex>().entity(active).unwrap())
        .unwrap();
    let next_footprint = *world
        .get::<Footprint>(world.resource::<BuildingIndex>().entity(next).unwrap())
        .unwrap();
    let only_slot = next_footprint.perimeter_cells()[0];
    for cell in next_footprint.perimeter_cells() {
        if cell != only_slot {
            map.set_blocked(cell, true);
        }
    }

    // Worker 1 finishes the active site next tick; worker 5 is still walking
    // to it with the same site as its only assignment.
    let slot = active_footprint.perimeter_cells()[0];
    world.entity_mut(builder).remove::<MoveOrder>();
    world.entity_mut(builder).insert((
        SimPosition::new(map.cell_center(slot)),
        WorkerTask::Constructing {
            building: active,
            resume: None,
        },
    ));
    let walker = spawn_unit(
        &mut world,
        UnitId(5),
        TeamId(1),
        Vec2::new(4.5, 4.5),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    let walker_slot = active_footprint.perimeter_cells()[1];
    world.entity_mut(walker).insert((
        Carry::Empty,
        GatherProgress::default(),
        WorkerTask::ToConstruction {
            building: active,
            slot: walker_slot,
            resume: None,
        },
        MoveOrder {
            waypoints: vec![map.cell_center(walker_slot)],
            next: 0,
            goal: walker_slot,
            map_revision: map.revision(),
            last_failed_replan: None,
            confine: None,
        },
    ));
    let active_entity = world.resource::<BuildingIndex>().entity(active).unwrap();
    world
        .get_mut::<Building>(active_entity)
        .unwrap()
        .construction
        .progress_seconds =
        building_spec(BuildingKind::Wall).build_seconds as f32 - SIM_STEP_SECONDS;

    step_construction(&mut world, &map, SIM_STEP_SECONDS);

    let state = world.get::<Building>(active_entity).unwrap().construction;
    assert!(state.complete);
    assert_eq!(
        state.progress_seconds,
        building_spec(BuildingKind::Wall).build_seconds as f32,
        "completion clamps progress at the catalogue build time"
    );
    assert!(
        matches!(
            world.get::<WorkerTask>(builder),
            Some(WorkerTask::ToConstruction { building, .. }) if *building == next
        ),
        "the lower UnitId wins the next site's only free slot"
    );
    assert_eq!(
        world.get::<WorkerTask>(walker),
        Some(&WorkerTask::Idle),
        "the en-route worker is released too, and loses the ordered race"
    );
    let next_progress = world
        .get::<Building>(world.resource::<BuildingIndex>().entity(next).unwrap())
        .unwrap()
        .construction
        .progress_seconds;
    assert_eq!(
        next_progress, 0.0,
        "a worker assigned during the release does not advance until a later tick"
    );
}

/// Assignment remembers the worker's gathering source (from any gathering
/// task state), and a construction-to-construction transfer keeps the
/// original resume; an explicit stop discards it with the task.
#[test]
fn construction_assignment_remembers_and_preserves_the_gathering_source() {
    for task in [
        WorkerTask::ToSource {
            source: ResourceId(7),
            slot: GridPos::new(2, 2),
        },
        WorkerTask::Gathering {
            source: ResourceId(7),
        },
        WorkerTask::ToDropoff {
            source: ResourceId(7),
            dropoff: BuildingId(99),
            slot: GridPos::new(2, 2),
        },
    ] {
        let (mut world, mut map, worker) = setup_build_test();
        world.entity_mut(worker).insert(task.clone());
        let placed = apply_player_command(
            &mut world,
            &mut map,
            PlayerCommand::PlaceBuilding {
                issuer: TeamId(1),
                kind: BuildingKind::Bunkhouse,
                anchor: GridPos::new(13, 10),
            },
        );
        assert_eq!(placed.reject, None, "{task:?} placement rejected");
        assert!(
            matches!(
                world.get::<WorkerTask>(worker),
                Some(WorkerTask::ToConstruction {
                    building: BuildingId(10),
                    resume: Some(ResourceId(7)),
                    ..
                })
            ),
            "{task:?}: the gathering source must be remembered"
        );

        // A transfer to another site keeps the original resume. Automatic
        // staffing never steals an assigned worker, so the transfer is the
        // explicit resume command.
        let wall = place_test_wall(&mut world, &mut map, GridPos::new(20, 10));
        let transfer = apply_player_command(
            &mut world,
            &mut map,
            PlayerCommand::ResumeConstruction {
                issuer: TeamId(1),
                workers: vec![UnitId(1)],
                building: wall,
            },
        );
        assert_eq!(transfer.reject, None, "{task:?}: transfer rejected");
        assert!(
            matches!(
                world.get::<WorkerTask>(worker),
                Some(WorkerTask::ToConstruction {
                    building,
                    resume: Some(ResourceId(7)),
                    ..
                }) if *building == wall
            ),
            "{task:?}: the resume must survive construction-to-construction"
        );

        // An explicit stop discards the remembered source with the task.
        let stop = apply_player_command(
            &mut world,
            &mut map,
            PlayerCommand::Units(UnitCommand {
                issuer: TeamId(1),
                units: vec![UnitId(1)],
                kind: UnitCommandKind::Stop,
            }),
        );
        assert_eq!(stop.accepted_units, vec![UnitId(1)]);
        assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
        let resumed = apply_player_command(
            &mut world,
            &mut map,
            PlayerCommand::ResumeConstruction {
                issuer: TeamId(1),
                workers: vec![UnitId(1)],
                building: wall,
            },
        );
        assert_eq!(resumed.reject, None);
        assert!(
            matches!(
                world.get::<WorkerTask>(worker),
                Some(WorkerTask::ToConstruction { resume: None, .. })
            ),
            "{task:?}: Stop must discard the remembered source"
        );
    }
}

#[test]
fn completed_depot_gains_dropoff_exactly_once() {
    let (mut world, mut map, worker) = setup_build_test();
    world.insert_resource(GrantLog::default());
    world.add_observer(|insert: On<Insert, Dropoff>, mut log: ResMut<GrantLog>| {
        log.0.push(insert.entity);
    });

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Depot,
            anchor: GridPos::new(13, 10),
        },
    );
    assert_eq!(result.reject, None);
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        425
    );

    let building_entity = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("building registered");
    for _ in 0..1000 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
        if world
            .get::<Building>(building_entity)
            .unwrap()
            .construction
            .complete
        {
            break;
        }
    }
    let state = world.get::<Building>(building_entity).unwrap();
    assert!(state.construction.complete);
    assert_eq!(
        world.get::<Dropoff>(building_entity),
        Some(&Dropoff { team: TeamId(1) })
    );
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));

    // Further ticks never grant a second marker or restart work.
    for _ in 0..10 {
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
    }
    assert_eq!(
        world.get::<Dropoff>(building_entity),
        Some(&Dropoff { team: TeamId(1) })
    );
    assert_eq!(
        world
            .resource::<GrantLog>()
            .0
            .iter()
            .filter(|entity| **entity == building_entity)
            .count(),
        1,
        "completion inserted/replaced the Depot Dropoff more than once"
    );
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
}

#[test]
fn completed_barracks_gains_an_empty_production_queue() {
    let (mut world, mut map, _worker) = setup_build_test();

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Barracks,
            anchor: GridPos::new(13, 10),
        },
    );
    assert_eq!(result.reject, None);
    let building_entity = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("building registered");
    assert!(world.get::<ProductionQueue>(building_entity).is_none());

    for _ in 0..1000 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
        if world
            .get::<Building>(building_entity)
            .unwrap()
            .construction
            .complete
        {
            break;
        }
    }
    assert!(
        world
            .get::<Building>(building_entity)
            .unwrap()
            .construction
            .complete
    );
    let queue = world
        .get::<ProductionQueue>(building_entity)
        .expect("completed producer owns a queue");
    assert!(queue.jobs.is_empty());
    assert_eq!(queue.progress_seconds, 0.0);
    assert_eq!(queue.blocked, None);
}

#[test]
fn completed_building_never_gains_a_resource_source() {
    // Completion grants are Dropoff (Depot) and the producer queue —
    // the Farm resource grant is deleted with the Farm kind, so a real
    // completion must never leave a ResourceSource on the building entity
    // or a new entry in the ResourceIndex.
    let (mut world, mut map, _worker) = setup_build_test();

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Barracks,
            anchor: GridPos::new(13, 10),
        },
    );
    assert_eq!(result.reject, None, "Barracks placement rejected");
    let barracks = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("barracks registered");
    for _ in 0..2000 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
        if world
            .get::<Building>(barracks)
            .unwrap()
            .construction
            .complete
        {
            break;
        }
    }

    assert!(
        world
            .get::<Building>(barracks)
            .unwrap()
            .construction
            .complete,
        "Barracks never completed"
    );
    assert!(world.get::<ResourceSource>(barracks).is_none());
    let mut sources = world.query::<&ResourceSource>();
    assert_eq!(sources.iter(&world).count(), 0);
    assert_eq!(
        world
            .get_resource::<ResourceIndex>()
            .map(|index| index.iter().count())
            .unwrap_or(0),
        0
    );
}

#[test]
fn placement_rejects_a_footprint_under_a_standing_unit() {
    let (mut world, mut map, _worker) = setup_build_test();
    let anchor = GridPos::new(13, 10);
    // A live unit stands inside the would-be footprint.
    spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        map.cell_center(GridPos::new(13, 10)),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor,
        },
    );

    assert_eq!(result.reject, Some(RejectReason::Occupied));

    // No cost was charged and no footprint cell was blocked.
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        500
    );
    for cell in Footprint::new(anchor, 2, 2).cells() {
        assert!(map.is_walkable(cell), "footprint cell {cell:?} blocked");
    }
    assert_eq!(
        world
            .get_resource::<BuildingIndex>()
            .map(|index| index.iter().count())
            .unwrap_or(0),
        0
    );
}

/// An unexplored footprint that overlaps a hidden enemy unit and its move
/// goal must reject `Unexplored` before the occupancy scan runs — never
/// `Occupied`, which would leak the hidden unit/goal through the preview.
#[test]
fn unexplored_footprint_rejects_unexplored_never_occupied() {
    let (mut world, mut map, _worker) = setup_build_test();
    let scout = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(24.5, 10.5),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world.entity_mut(scout).insert(MoveOrder {
        waypoints: vec![],
        next: 0,
        goal: GridPos::new(25, 11),
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });
    reveal(&mut world, &map);
    assert!(
        !explored_by(&world, TeamId(1), GridPos::new(24, 10)),
        "the planned footprint is unexplored ground"
    );

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(24, 10),
        },
    );

    assert_eq!(
        result.reject,
        Some(RejectReason::Unexplored),
        "unexplored ground rejects before the occupancy scan can leak the hidden unit or goal"
    );
}

/// Explored-but-not-visible ground must not leak a hidden enemy occupant
/// through `Occupied` either: the preview/validation scan skips occupants
/// the issuer cannot see, and acceptance displaces the unit clear of the
/// footprint instead of entombing it under blocked cells.
#[test]
fn hidden_enemy_inside_footprint_does_not_block_and_is_displaced() {
    let (mut world, mut map, worker) = setup_build_test();
    let anchor = GridPos::new(13, 10);
    reveal(&mut world, &map);
    assert!(explored_by(&world, TeamId(1), anchor));

    // Vision withdraws: the footprint stays explored but leaves current
    // visibility, so an enemy standing on it is genuinely hidden.
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(50.5, 50.5)));
    refresh_visibility(&mut world, &map);
    assert!(
        explored_by(&world, TeamId(1), anchor) && !visible_to(&world, TeamId(1), anchor),
        "the footprint is explored fog, not current vision"
    );

    let enemy = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        map.cell_center(GridPos::new(14, 11)),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );

    assert!(
        validate_placement(&world, &map, TeamId(1), BuildingKind::Bunkhouse, anchor).is_ok(),
        "a hidden occupant must not surface as `Occupied` through the preview seam"
    );

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor,
        },
    );
    assert_eq!(result.reject, None);

    // The hidden unit survives — displaced to open ground, not entombed.
    let cell = map.world_to_cell(world.get::<SimPosition>(enemy).unwrap().current);
    assert!(
        !Footprint::new(anchor, 2, 2).cells().contains(&cell) && map.is_walkable(cell),
        "the displaced unit stands on open ground outside the footprint: {cell:?}"
    );
}

/// A hidden enemy move goal inside the footprint is likewise invisible to
/// the preview seam; acceptance retargets the order to open ground so the
/// preserved route can never strand on blocked cells.
#[test]
fn hidden_enemy_goal_inside_footprint_is_retargeted_on_acceptance() {
    let (mut world, mut map, worker) = setup_build_test();
    let anchor = GridPos::new(13, 10);
    reveal(&mut world, &map);
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(50.5, 50.5)));
    refresh_visibility(&mut world, &map);
    assert!(!visible_to(&world, TeamId(1), anchor));

    // The hidden enemy walks toward a cell the footprint will cover.
    let enemy = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        map.cell_center(GridPos::new(40, 40)),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world.entity_mut(enemy).insert(MoveOrder {
        waypoints: vec![],
        next: 0,
        goal: GridPos::new(14, 11),
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });

    assert!(validate_placement(&world, &map, TeamId(1), BuildingKind::Bunkhouse, anchor).is_ok());
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor,
        },
    );
    assert_eq!(result.reject, None);

    let order = world.get::<MoveOrder>(enemy).expect("order preserved");
    assert_ne!(
        order.goal,
        GridPos::new(14, 11),
        "the covered goal is retargeted off the footprint"
    );
    assert!(
        map.is_walkable(order.goal) && !Footprint::new(anchor, 2, 2).cells().contains(&order.goal),
        "the new goal {goal:?} is open ground outside the footprint",
        goal = order.goal
    );
}

/// Review item: a hidden enemy's `MoveOrder` goal is order intent no foreign
/// team can observe — admitting it because the goal *cell* sits on currently
/// visible ground would seed an `Occupied` reject that maps the unseen
/// unit's destination. The footprint must validate and accept like
/// identical empty ground; the covered goal still retargets on acceptance.
#[test]
fn hidden_enemy_goal_on_visible_ground_does_not_reject_placement() {
    let (mut world, mut map, _worker) = setup_build_test();
    let anchor = GridPos::new(13, 10);
    reveal(&mut world, &map);
    assert!(visible_to(&world, TeamId(1), GridPos::new(14, 11)));

    // The enemy itself stands far outside Team 1's vision (hidden); only
    // its reserved goal lies on seen ground inside the footprint.
    let enemy = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        map.cell_center(GridPos::new(50, 50)),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world.entity_mut(enemy).insert(MoveOrder {
        waypoints: vec![],
        next: 0,
        goal: GridPos::new(14, 11),
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });
    assert!(!visible_to(&world, TeamId(1), GridPos::new(50, 50)));

    assert!(
        validate_placement(&world, &map, TeamId(1), BuildingKind::Bunkhouse, anchor).is_ok(),
        "an unseen enemy's goal must not surface as `Occupied` on visible ground"
    );
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor,
        },
    );
    assert_eq!(result.reject, None);

    // Acceptance still protects the hidden unit's order: the covered goal
    // retargets off the footprint exactly as on hidden ground.
    let order = world.get::<MoveOrder>(enemy).expect("order preserved");
    assert_ne!(
        order.goal,
        GridPos::new(14, 11),
        "the covered goal is retargeted off the footprint"
    );
    assert!(
        map.is_walkable(order.goal) && !Footprint::new(anchor, 2, 2).cells().contains(&order.goal),
        "the new goal {goal:?} is open ground outside the footprint",
        goal = order.goal
    );
}

/// A hidden attack-move destination inside the footprint retargets in
/// lockstep with the route goal: a stale destination would make the next
/// combat tick's `resume_destination` discard the fresh route and fail
/// re-pathing onto the now-blocked cell — the unit stops while its order
/// lives forever.
#[test]
fn hidden_attack_move_destination_retargets_with_the_route() {
    let (mut world, mut map, worker) = setup_build_test();
    let anchor = GridPos::new(13, 10);
    reveal(&mut world, &map);
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(50.5, 50.5)));
    refresh_visibility(&mut world, &map);

    // The hidden enemy attack-moves toward a cell the footprint will
    // cover. A Guard, not a Worker: `step_combat` skips units whose
    // kind has no combat spec, so only a combatant exercises the
    // `resume_destination` interaction under test.
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });
    let enemy = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        map.cell_center(GridPos::new(40, 40)),
        UnitKind::Guard,
        unit_spec(UnitKind::Guard).speed,
    );
    world.entity_mut(enemy).insert(MoveOrder {
        waypoints: vec![],
        next: 0,
        goal: GridPos::new(14, 11),
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });
    world.entity_mut(enemy).insert(CombatOrder::AttackMove {
        destination: GridPos::new(14, 11),
        target: None,
        last_target_cell: None,
    });

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor,
        },
    );
    assert_eq!(result.reject, None);

    let goal = world.get::<MoveOrder>(enemy).expect("order preserved").goal;
    let combat = world.get::<CombatOrder>(enemy).unwrap();
    let CombatOrder::AttackMove { destination, .. } = *combat else {
        panic!("combat order must stay an attack-move");
    };
    assert_eq!(
        destination, goal,
        "the attack-move destination must move in lockstep with the route goal"
    );
    assert!(
        map.is_walkable(goal) && !Footprint::new(anchor, 2, 2).cells().contains(&goal),
        "the shared new goal {goal:?} is open ground outside the footprint"
    );

    // The strand: one combat tick must not discard the retargeted route
    // (a stale destination made `resume_destination` drop it and fail to
    // re-path onto the blocked cell), and the unit must keep marching.
    // Twenty ticks (1 s) cannot cover the ~25-cell march, so the route
    // must still be live — arrival legitimately drops it.
    let before = world.get::<SimPosition>(enemy).unwrap().current;
    for _ in 0..20 {
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
    }
    assert!(
        world.get::<MoveOrder>(enemy).is_some(),
        "the combat tick must keep a live route toward the re-anchored destination"
    );
    let after = world.get::<SimPosition>(enemy).unwrap().current;
    assert_ne!(
        before, after,
        "the retargeted attack-mover must still march, not strand"
    );
}

/// Current vision restores the honest rejection: a *visible* enemy unit
/// inside the footprint still surfaces `Occupied` — the seam only hides
/// what the issuer genuinely cannot see.
#[test]
fn visible_enemy_inside_footprint_still_rejects_occupied() {
    let (mut world, mut map, _worker) = setup_build_test();
    let anchor = GridPos::new(13, 10);
    spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        map.cell_center(GridPos::new(14, 11)),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    reveal(&mut world, &map);
    assert!(visible_to(&world, TeamId(1), GridPos::new(14, 11)));

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor,
        },
    );
    assert_eq!(result.reject, Some(RejectReason::Occupied));
}

/// A completed 2×2 Bunkhouse of `team` standing on `anchor`, fully registered
/// (cells blocked, index updated) — the manual shape of an applied
/// placement, for knowledge-gate tests.
fn spawn_enemy_building(world: &mut World, map: &mut GridMap, team: TeamId, anchor: GridPos) {
    let footprint = Footprint::new(anchor, 2, 2);
    for cell in footprint.cells() {
        map.set_blocked(cell, true);
    }
    let id = BuildingId(77);
    let entity = world
        .spawn((
            Building {
                id,
                team,
                kind: BuildingKind::Bunkhouse,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete: true,
                },
            },
            footprint,
        ))
        .id();
    world
        .get_resource_or_insert_with(BuildingIndex::default)
        .insert(id, entity);
}

fn spawn_enemy_wall(world: &mut World, map: &mut GridMap, cell: GridPos) {
    map.set_blocked(cell, true);
    let id = BuildingId(77);
    let entity = world
        .spawn((
            Building {
                id,
                team: TeamId(2),
                kind: BuildingKind::Wall,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete: true,
                },
            },
            Footprint::new(cell, 1, 1),
        ))
        .id();
    world
        .get_resource_or_insert_with(BuildingIndex::default)
        .insert(id, entity);
}

/// A previously scouted, now hidden enemy building footprint must answer
/// the preview exactly like identical empty explored ground — `Occupied`
/// from walkability would map the hidden building directly. The committed
/// command stays honest: two real buildings can never overlap.
#[test]
fn seen_then_hidden_enemy_building_footprint_never_rejects_preview_occupied() {
    let (mut world, mut map, worker) = setup_build_test();
    let anchor = GridPos::new(13, 10);
    reveal(&mut world, &map);

    // Team 1 scouts the enemy building standing on the anchor.
    spawn_enemy_building(&mut world, &mut map, TeamId(2), anchor);
    refresh_visibility(&mut world, &map);
    assert!(visible_to(&world, TeamId(1), anchor));

    // Vision withdraws: the footprint stays explored but leaves current
    // visibility, so the building is genuinely hidden.
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(50.5, 50.5)));
    refresh_visibility(&mut world, &map);
    assert!(
        explored_by(&world, TeamId(1), anchor) && !visible_to(&world, TeamId(1), anchor),
        "the footprint is explored fog, not current vision"
    );

    assert!(
        validate_placement(&world, &map, TeamId(1), BuildingKind::Bunkhouse, anchor).is_ok(),
        "a hidden enemy building must not surface as `Occupied` through the preview seam"
    );

    // The committed command re-checks real occupancy: no overlap, no charge.
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor,
        },
    );
    assert_eq!(result.reject, Some(RejectReason::Occupied));
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        500
    );
}

#[test]
fn hidden_enemy_wall_does_not_change_gate_preview_but_commit_rejects_overlap() {
    let (mut world, mut map, worker) = setup_build_test();
    let gate = GridPos::new(13, 10);
    for y in 0..map.height() {
        if y != gate.y {
            map.set_blocked(GridPos::new(gate.x, y), true);
        }
    }
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(16.5, 10.5)));

    reveal(&mut world, &map);
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(50.5, 50.5)));
    refresh_visibility(&mut world, &map);
    assert!(
        explored_by(&world, TeamId(1), gate) && !visible_to(&world, TeamId(1), gate),
        "the empty ground should be explored but hidden"
    );

    let empty_ground = validate_placement(&world, &map, TeamId(1), BuildingKind::Gate, gate)
        .expect("empty ground Gate preview validates");
    assert_eq!(empty_ground, Footprint::new(gate, 1, 1));

    spawn_enemy_wall(&mut world, &mut map, gate);
    refresh_visibility(&mut world, &map);
    assert!(
        explored_by(&world, TeamId(1), gate) && !visible_to(&world, TeamId(1), gate),
        "the enemy Wall should be hidden in explored fog"
    );

    assert_eq!(
        validate_placement(&world, &map, TeamId(1), BuildingKind::Gate, gate)
            .expect("hidden occupancy must preview like identical empty ground"),
        empty_ground,
        "the preview must not map the hidden Wall"
    );

    let stockpile_before = world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile;
    let revision_before = map.revision();
    let committed = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Gate,
            anchor: gate,
        },
    );
    assert_eq!(committed.reject, Some(RejectReason::Occupied));
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile,
        stockpile_before
    );
    assert_eq!(map.revision(), revision_before);
}

#[test]
fn hidden_blocker_on_the_only_perimeter_cell_keeps_preview_valid_and_waits() {
    let (mut world, mut map, worker) = setup_build_test();
    let hidden_blocker = GridPos::new(13, 10);
    let gate = GridPos::new(12, 10);

    // Only the Gate cell and its east perimeter cell stay walkable; every
    // other approach cell is static terrain. A route is never part of the
    // floor, so the site stays placeable even when no worker can reach it.
    for y in 0..map.height() {
        for x in 0..map.width() {
            let cell = GridPos::new(x, y);
            if cell != gate && cell != hidden_blocker {
                map.set_blocked(cell, true);
            }
        }
    }

    reveal(&mut world, &map);
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(50.5, 50.5)));
    refresh_visibility(&mut world, &map);
    assert!(explored_by(&world, TeamId(1), hidden_blocker));
    assert!(!visible_to(&world, TeamId(1), hidden_blocker));

    let empty_ground = validate_placement(&world, &map, TeamId(1), BuildingKind::Gate, gate)
        .expect("empty chokepoint has one potential perimeter cell");
    assert_eq!(empty_ground, Footprint::new(gate, 1, 1));

    spawn_enemy_wall(&mut world, &mut map, hidden_blocker);
    refresh_visibility(&mut world, &map);
    assert!(!visible_to(&world, TeamId(1), hidden_blocker));
    assert_eq!(
        validate_placement(&world, &map, TeamId(1), BuildingKind::Gate, gate)
            .expect("a hidden blocker stays potential so the preview cannot map it"),
        empty_ground
    );

    let stockpile_before = world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile;
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Gate,
            anchor: gate,
        },
    );
    assert_eq!(result.reject, None, "paid site waits: {result:?}");
    assert_ne!(
        world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile,
        stockpile_before,
        "the accepted site was charged"
    );
    let site = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("site registered");
    assert_eq!(
        world
            .get::<Building>(site)
            .unwrap()
            .construction
            .progress_seconds,
        0.0
    );
    assert_eq!(
        world.get::<WorkerTask>(worker),
        Some(&WorkerTask::Idle),
        "no physically walkable approach cell leaves the site unstaffed"
    );
    assert!(world.get::<MoveOrder>(worker).is_none());
}

/// An unexplored perimeter cell is unknown ground, not a known blocker: when
/// the only potential approach cell hides a resource node, the preview must
/// give the player the benefit of the doubt instead of flipping to
/// `Unreachable` and revealing that something blocks the cell.
#[test]
fn unexplored_resource_on_the_only_perimeter_cell_keeps_preview_valid() {
    let (mut world, mut map, worker) = setup_build_test();
    let anchor = GridPos::new(20, 20);
    let footprint = Footprint::new(anchor, 2, 2);
    let hidden_resource = GridPos::new(22, 21);

    // From (12,20) every Bunkhouse cell is inside the ten-cell reveal circle,
    // while the southeast perimeter cell is just outside it.
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(12.5, 20.5)));
    reveal(&mut world, &map);
    for cell in footprint.cells() {
        assert!(explored_by(&world, TeamId(1), cell));
    }
    assert!(!explored_by(&world, TeamId(1), hidden_resource));

    for cell in footprint.perimeter_cells() {
        if cell != hidden_resource {
            map.set_blocked(cell, true);
        }
    }
    spawn_resource_source(
        &mut world,
        &mut map,
        ResourceId(90),
        ResourceKind::Scrap,
        hidden_resource,
        40,
    );

    assert_eq!(
        validate_placement(&world, &map, TeamId(1), BuildingKind::Bunkhouse, anchor),
        Ok(footprint),
        "unexplored ground must stay potential whether it is empty or hides a resource"
    );
}

/// Current vision keeps the honest rejection: a *visible* enemy building
/// footprint still surfaces `Occupied` — the seam only hides what the
/// issuer genuinely cannot see.
#[test]
fn visible_enemy_building_footprint_still_rejects_occupied() {
    let (mut world, mut map, _worker) = setup_build_test();
    let anchor = GridPos::new(13, 10);
    reveal(&mut world, &map);
    spawn_enemy_building(&mut world, &mut map, TeamId(2), anchor);
    refresh_visibility(&mut world, &map);
    assert!(visible_to(&world, TeamId(1), anchor));

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor,
        },
    );
    assert_eq!(result.reject, Some(RejectReason::Occupied));
}

/// Building visibility is classified once per footprint — the same
/// any-cell rule presentation/combat use: with only one edge cell in
/// current vision the whole building is already on screen and pickable,
/// so its far-side cells must answer `Occupied` honestly instead of
/// pretending to be free ground that flips to `Occupied` at apply time.
#[test]
fn partially_visible_enemy_building_exposes_whole_footprint_as_occupied() {
    let (mut world, mut map, worker) = setup_build_test();
    let building_anchor = GridPos::new(18, 16);

    // Scout the ground so every relevant cell is explored.
    world
        .entity_mut(worker)
        .insert(SimPosition::new(map.cell_center(GridPos::new(17, 12))));
    reveal(&mut world, &map);
    spawn_enemy_building(&mut world, &mut map, TeamId(2), building_anchor);
    refresh_visibility(&mut world, &map);

    // Withdraw to where only the near corner stays in current vision:
    // the building is on screen (the predicate is any-cell) while its
    // far cells are explored fog.
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(10.5, 10.5)));
    refresh_visibility(&mut world, &map);
    assert!(visible_to(
        &world,
        TeamId(1),
        Footprint::new(building_anchor, 2, 2)
    ));
    assert!(visible_to(&world, TeamId(1), GridPos::new(18, 16)));
    assert!(!visible_to(&world, TeamId(1), GridPos::new(19, 17)));
    assert!(explored_by(&world, TeamId(1), GridPos::new(19, 17)));

    // A proposed footprint overlapping only the hidden far cells must
    // reject `Occupied` at validation, matching the committed command.
    assert!(
        matches!(
            validate_placement(
                &world,
                &map,
                TeamId(1),
                BuildingKind::Bunkhouse,
                GridPos::new(19, 16)
            ),
            Err(RejectReason::Occupied)
        ),
        "a partially visible building's hidden cells are not free ground"
    );
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(19, 16),
        },
    );
    assert_eq!(result.reject, Some(RejectReason::Occupied));
}

/// A sibling already moving to a cell inside the footprint has that goal
/// reserved: accepting the placement would block the goal and strand the
/// unit on a preserved order that can never replan onto blocked cells.
#[test]
fn placement_rejects_a_footprint_over_a_reserved_goal() {
    let (mut world, mut map, _worker) = setup_build_test();
    let anchor = GridPos::new(13, 10);
    let sibling = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        map.cell_center(GridPos::new(8, 8)),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world.entity_mut(sibling).insert(MoveOrder {
        waypoints: vec![map.cell_center(GridPos::new(13, 10))],
        next: 0,
        goal: GridPos::new(13, 10),
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor,
        },
    );

    assert_eq!(result.reject, Some(RejectReason::Occupied));
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        500
    );
    for cell in Footprint::new(anchor, 2, 2).cells() {
        assert!(map.is_walkable(cell), "footprint cell {cell:?} blocked");
    }
    assert_eq!(
        world.get::<MoveOrder>(sibling).map(|order| order.goal),
        Some(GridPos::new(13, 10)),
        "rejection must leave the sibling's order untouched"
    );
}

/// Every own move goal reserves the footprint: placement no longer has a
/// prechosen builder whose old order is exempt, so a worker already moving
/// into the proposed cells rejects `Occupied` without spending.
#[test]
fn own_move_goal_reserves_the_footprint() {
    let (mut world, mut map, worker) = setup_build_test();
    let anchor = GridPos::new(13, 10);
    world.entity_mut(worker).insert(MoveOrder {
        waypoints: vec![map.cell_center(anchor)],
        next: 0,
        goal: anchor,
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor,
        },
    );

    assert_eq!(result.reject, Some(RejectReason::Occupied));
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        500,
        "a rejected placement never spends"
    );
    assert_eq!(
        world
            .get_resource::<BuildingIndex>()
            .map(|index| index.iter().count())
            .unwrap_or(0),
        0
    );
    assert_eq!(
        world.get::<MoveOrder>(worker).map(|order| order.goal),
        Some(anchor),
        "the worker's own goal is untouched"
    );
}

#[test]
fn placement_slot_is_not_assigned_onto_a_live_unit() {
    let (mut world, mut map, worker) = setup_build_test();
    // An idle unit squats on the footprint's first perimeter candidate,
    // which an empty reservation set would hand to the builder.
    let squatter_cell = GridPos::new(12, 9);
    let squatter = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        map.cell_center(squatter_cell),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world.entity_mut(squatter).insert(WorkerTask::Idle);

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(13, 10),
        },
    );
    assert_eq!(result.reject, None);

    let task = world.get::<WorkerTask>(worker).unwrap().clone();
    let WorkerTask::ToConstruction {
        building: BuildingId(10),
        slot,
        ..
    } = task
    else {
        panic!("expected ToConstruction, got {task:?}");
    };
    assert_ne!(
        slot, squatter_cell,
        "builder was sent onto a live unit's cell"
    );

    // With an unoccupied slot the builder actually reaches the site and
    // starts building instead of being separated off its slot forever.
    run_until_constructing(&mut world, &map, worker);
}

/// A footprint whose only usable approach cells are physically disconnected
/// from every worker still validates and is paid for: the floor checks
/// potential cells, not worker connectivity, and the site waits unstaffed.
#[test]
fn placement_accepts_a_disconnected_perimeter_and_waits() {
    let (mut world, mut map, worker) = setup_build_test();
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(8.5, 6.5)));

    // Solid wall at x = 10 with a two-cell gap at (10, 5)–(10, 6). The
    // 2×2 Bunkhouse footprint covers the whole gap plus one column past it,
    // so every free approach slot lies on the far side.
    for y in 0..64 {
        if y != 5 && y != 6 {
            map.set_blocked(GridPos::new(10, y), true);
        }
    }

    // Squatters occupy every builder-side perimeter cell so slot selection
    // is forced onto the far side of the footprint.
    for (id, cell) in [
        (2, GridPos::new(9, 4)),
        (3, GridPos::new(9, 5)),
        (4, GridPos::new(9, 6)),
        (5, GridPos::new(9, 7)),
    ] {
        spawn_unit(
            &mut world,
            UnitId(id),
            TeamId(1),
            map.cell_center(cell),
            UnitKind::Worker,
            unit_spec(UnitKind::Worker).speed,
        );
    }

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(10, 5),
        },
    );

    assert_eq!(result.reject, None, "disconnected site waits: {result:?}");

    // Exactly one paid site; the unreachable worker retains its old state.
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        450
    );
    let site = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("site registered");
    assert_eq!(world.resource::<IdAllocator>().next_building, 11);
    assert_eq!(
        world
            .get::<Building>(site)
            .unwrap()
            .construction
            .progress_seconds,
        0.0
    );
    for cell in Footprint::new(GridPos::new(10, 5), 2, 2).cells() {
        assert!(!map.is_walkable(cell), "footprint cell {cell:?} unblocked");
    }
    assert!(world.get::<MoveOrder>(worker).is_none());
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
}

/// A footprint with no potential immediate-perimeter cell at all rejects
/// `Unreachable` before spending — the one worker-independent floor.
#[test]
fn no_potential_perimeter_rejects_unreachable_without_spending() {
    let (mut world, mut map, worker) = setup_build_test();
    let anchor = GridPos::new(13, 10);
    let footprint = Footprint::new(anchor, 1, 1);
    for cell in footprint.perimeter_cells() {
        map.set_blocked(cell, true);
    }
    let revision = map.revision();
    let stockpile_before = world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile;

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Wall,
            anchor,
        },
    );

    assert_eq!(result.reject, Some(RejectReason::Unreachable));
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile,
        stockpile_before,
        "a floor rejection never spends"
    );
    assert_eq!(world.resource::<IdAllocator>().next_building, 10);
    assert_eq!(
        world
            .get_resource::<BuildingIndex>()
            .map(|index| index.iter().count())
            .unwrap_or(0),
        0
    );
    assert_eq!(map.revision(), revision, "no footprint was claimed");
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    assert!(world.get::<MoveOrder>(worker).is_none());
}

/// Spawns a Team-1 worker with the standard economy bundle and one task.
fn spawn_test_worker(world: &mut World, id: u32, position: Vec2, task: WorkerTask) -> Entity {
    let entity = spawn_unit(
        world,
        UnitId(id),
        TeamId(1),
        position,
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world
        .entity_mut(entity)
        .insert((Carry::Empty, GatherProgress::default(), task));
    entity
}

/// With no workers at all a placement is still a valid, paid site: exactly
/// one footprint and deduction, and no progress until a worker exists.
#[test]
fn placement_with_no_workers_pays_once_and_never_progresses() {
    let mut world = World::new();
    let mut economy = TeamEconomy::default();
    economy.insert_team(
        TeamId(1),
        ResourceStockpile {
            food: 500,
            scrap: 500,
            coal: 500,
            crystals: 0,
        },
    );
    world.insert_resource(economy);
    world.insert_resource(IdAllocator::new(10, 10, 10));
    let mut map = GridMap::new(64, 64);
    let anchor = GridPos::new(13, 10);

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor,
        },
    );
    assert_eq!(result.reject, None, "workerless placement: {result:?}");
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        450
    );
    let site = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("site registered");
    assert_eq!(world.resource::<IdAllocator>().next_building, 11);
    assert_eq!(
        world.get::<Footprint>(site),
        Some(&Footprint::new(anchor, 2, 2))
    );
    let footprint = Footprint::new(anchor, 2, 2);
    for cell in footprint.cells() {
        assert!(!map.is_walkable(cell));
    }

    for _ in 0..100 {
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
    }
    let state = world.get::<Building>(site).unwrap().construction;
    assert_eq!(state.progress_seconds, 0.0);
    assert!(!state.complete);
}

/// A new site never steals from an existing construction assignment or an
/// accepted explicit Move; the unstaffed site simply waits at zero progress.
#[test]
fn placement_does_not_steal_from_another_site_or_accepted_move() {
    let (mut world, mut map, worker) = setup_build_test();
    let first = place_test_wall(&mut world, &mut map, GridPos::new(13, 10));
    assert!(matches!(
        world.get::<WorkerTask>(worker),
        Some(WorkerTask::ToConstruction { building, .. }) if *building == first
    ));

    // A second worker under a real accepted Move is equally unavailable:
    // placement must preserve the exact order and leave its task Idle.
    let mover = spawn_test_worker(&mut world, 2, Vec2::new(8.5, 8.5), WorkerTask::Idle);
    let move_target = map.cell_center(GridPos::new(8, 12));
    let move_outcome = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Units(UnitCommand {
            issuer: TeamId(1),
            units: vec![UnitId(2)],
            kind: UnitCommandKind::Move {
                target: move_target,
            },
        }),
    );
    assert_eq!(move_outcome.accepted_units, vec![UnitId(2)]);
    let order_before = world
        .get::<MoveOrder>(mover)
        .expect("an accepted Move installs its order")
        .clone();

    let second = place_test_wall(&mut world, &mut map, GridPos::new(20, 20));
    assert!(assigned_builders(&world, second).is_empty());
    let second_entity = world.resource::<BuildingIndex>().entity(second).unwrap();
    assert_eq!(
        world
            .get::<Building>(second_entity)
            .unwrap()
            .construction
            .progress_seconds,
        0.0
    );
    assert_eq!(assigned_builders(&world, first), vec![UnitId(1)]);
    assert_eq!(
        world.get::<WorkerTask>(mover),
        Some(&WorkerTask::Idle),
        "automatic staffing must not cancel an accepted explicit Move"
    );
    let order_after = world
        .get::<MoveOrder>(mover)
        .expect("the accepted Move order survives the placement");
    assert_eq!(order_after.goal, order_before.goal);
    assert_eq!(order_after.next, order_before.next);
    assert_eq!(order_after.waypoints, order_before.waypoints);
    assert_eq!(order_after.map_revision, order_before.map_revision);
    assert_eq!(
        order_after.last_failed_replan,
        order_before.last_failed_replan
    );
}

/// Ranking recruits idle workers before gatherers even when a gatherer is
/// nearer, then by squared distance inside each group: the higher-ID but
/// nearer gatherer wins the only gatherer slot.
#[test]
fn placement_ranks_idle_before_gatherers_and_never_admits_a_fifth() {
    let (mut world, mut map, _) = setup_build_test();
    spawn_test_worker(&mut world, 2, Vec2::new(45.5, 45.5), WorkerTask::Idle);
    spawn_test_worker(&mut world, 3, Vec2::new(46.5, 46.5), WorkerTask::Idle);
    let farther_gatherer = spawn_test_worker(
        &mut world,
        4,
        Vec2::new(28.5, 28.5),
        WorkerTask::ToSource {
            source: ResourceId(1),
            slot: GridPos::new(28, 28),
        },
    );
    spawn_test_worker(
        &mut world,
        5,
        Vec2::new(29.5, 29.5),
        WorkerTask::Gathering {
            source: ResourceId(2),
        },
    );

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Wall,
            anchor: GridPos::new(30, 30),
        },
    );
    assert_eq!(result.reject, None, "placement rejected: {result:?}");

    // The three idle workers and the nearer higher-ID (5) gatherer fill the
    // four slots; a `(group, UnitId)` comparator would pick the farther id 4
    // and fail here. The farther id-4 gatherer stays on its job.
    assert_eq!(
        assigned_builders(&world, BuildingId(10)),
        vec![UnitId(1), UnitId(2), UnitId(3), UnitId(5)]
    );
    assert_eq!(
        world.get::<WorkerTask>(farther_gatherer),
        Some(&WorkerTask::ToSource {
            source: ResourceId(1),
            slot: GridPos::new(28, 28)
        })
    );
    let mut slots: Vec<GridPos> = [UnitId(1), UnitId(2), UnitId(3), UnitId(5)]
        .into_iter()
        .map(|id| {
            let entity = world.resource::<UnitIndex>().entity(id).unwrap();
            match world.get::<WorkerTask>(entity).unwrap() {
                WorkerTask::ToConstruction { slot, .. } => *slot,
                task => panic!("{id:?} not tasked to the new site: {task:?}"),
            }
        })
        .collect();
    slots.sort_unstable_by_key(|cell| (cell.x, cell.y));
    slots.dedup();
    assert_eq!(slots.len(), 4, "each builder claims a distinct slot");
}

/// An idle tie at the fourth-slot boundary keeps the lower `UnitId`; the
/// higher stays `Idle`.
#[test]
fn placement_breaks_an_idle_distance_tie_by_unit_id() {
    let (mut world, mut map, worker) = setup_build_test();
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(29.5, 30.5)));
    spawn_test_worker(&mut world, 2, Vec2::new(28.5, 30.5), WorkerTask::Idle);
    spawn_test_worker(&mut world, 3, Vec2::new(27.5, 30.5), WorkerTask::Idle);
    // Two equidistant outer candidates: id 4 and id 5 tie for the fourth
    // slot, so the stable `UnitId` order admits 4 and leaves 5 idle.
    spawn_test_worker(&mut world, 4, Vec2::new(26.5, 30.5), WorkerTask::Idle);
    spawn_test_worker(&mut world, 5, Vec2::new(30.5, 26.5), WorkerTask::Idle);

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Wall,
            anchor: GridPos::new(30, 30),
        },
    );
    assert_eq!(result.reject, None, "placement rejected: {result:?}");

    assert_eq!(
        assigned_builders(&world, BuildingId(10)),
        vec![UnitId(1), UnitId(2), UnitId(3), UnitId(4)]
    );
    let loser = world.resource::<UnitIndex>().entity(UnitId(5)).unwrap();
    assert_eq!(world.get::<WorkerTask>(loser), Some(&WorkerTask::Idle));
    assert!(world.get::<MoveOrder>(loser).is_none());
}

/// A nearer candidate sealed in a pocket is skipped, and the farther
/// reachable worker is staffed instead.
#[test]
fn placement_skips_an_unreachable_closer_candidate() {
    let (mut world, mut map, worker) = setup_build_test();
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(10.5, 10.5)));
    let pocket_cell = GridPos::new(27, 27);
    for dx in -1..=1 {
        for dy in -1..=1 {
            if dx != 0 || dy != 0 {
                map.set_blocked(GridPos::new(pocket_cell.x + dx, pocket_cell.y + dy), true);
            }
        }
    }
    let pocket = spawn_test_worker(
        &mut world,
        2,
        map.cell_center(pocket_cell),
        WorkerTask::Idle,
    );

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Wall,
            anchor: GridPos::new(30, 30),
        },
    );
    assert_eq!(result.reject, None, "placement rejected: {result:?}");

    assert_eq!(
        world.get::<WorkerTask>(pocket),
        Some(&WorkerTask::Idle),
        "the sealed but closer candidate is skipped"
    );
    assert!(world.get::<MoveOrder>(pocket).is_none());
    assert_eq!(
        assigned_builders(&world, BuildingId(10)),
        vec![UnitId(1)],
        "the farther reachable worker is staffed instead"
    );
}

/// A 1×1 site with a single free perimeter cell admits one worker already
/// standing on it: the assignment is route-free and reserves the cell once,
/// so a second candidate is rejected `Crowded`.
#[test]
fn crowded_one_cell_perimeter_uses_the_empty_route_once() {
    let (mut world, mut map, worker) = setup_build_test();
    let anchor = GridPos::new(30, 30);
    let slot = GridPos::new(29, 30);
    for cell in Footprint::new(anchor, 1, 1).perimeter_cells() {
        if cell != slot {
            map.set_blocked(cell, true);
        }
    }
    world.entity_mut(worker).insert((
        SimPosition::new(map.cell_center(slot)),
        WorkerTask::Gathering {
            source: ResourceId(3),
        },
    ));
    let other = spawn_test_worker(&mut world, 2, Vec2::new(20.5, 20.5), WorkerTask::Idle);

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Wall,
            anchor,
        },
    );
    assert_eq!(result.reject, None, "placement rejected: {result:?}");

    assert!(matches!(
        world.get::<WorkerTask>(worker),
        Some(WorkerTask::ToConstruction {
            building: BuildingId(10),
            slot: assigned,
            resume: Some(ResourceId(3)),
        }) if *assigned == slot
    ));
    assert!(
        world.get::<MoveOrder>(worker).is_none(),
        "standing on the slot needs no route"
    );
    assert_eq!(
        world.get::<WorkerTask>(other),
        Some(&WorkerTask::Idle),
        "the only slot is already claimed"
    );
    assert_eq!(assigned_builders(&world, BuildingId(10)), vec![UnitId(1)]);
}

#[test]
fn abandoned_site_never_progresses_without_a_builder() {
    let (mut world, mut map, _worker) = setup_build_test();
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(13, 10),
        },
    );
    assert!(result.reject.is_none(), "placement rejected: {result:?}");
    let building = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("allocated building registered");

    // Stop cancels the builder's task before he ever reaches the site.
    let stop = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Units(UnitCommand {
            issuer: TeamId(1),
            units: vec![UnitId(1)],
            kind: UnitCommandKind::Stop,
        }),
    );
    assert_eq!(stop.accepted_units, vec![UnitId(1)]);
    assert!(
        assigned_builders(&world, world.get::<Building>(building).unwrap().id).is_empty(),
        "Stop must release the construction claim"
    );
    let progress_before = world
        .get::<Building>(building)
        .unwrap()
        .construction
        .progress_seconds;

    for _ in 0..400 {
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
    }

    let state = &world.get::<Building>(building).unwrap().construction;
    assert!(!state.complete, "an abandoned site must never complete");
    assert_eq!(
        state.progress_seconds, progress_before,
        "a site with no active builder must not advance"
    );
}

/// A hidden occupant displaced onto the only approach cell leaves the paid
/// site waiting: the assignment skips the now-visible live cell instead of
/// charging and then dropping the gathering worker to Idle.
/// A friendly non-worker squatting on the only walkable perimeter cell still
/// passes preview/apply — the floor is knowledge-based and ignores temporary
/// unit claims — but staffing cannot hand that reserved cell to a worker, so
/// the paid site waits empty at zero progress.
#[test]
fn non_worker_perimeter_occupancy_passes_the_floor_but_not_staffing() {
    let (mut world, mut map, worker) = setup_build_test();
    let anchor = GridPos::new(30, 30);
    let only_cell = GridPos::new(29, 30);
    let footprint = Footprint::new(anchor, 1, 1);
    for cell in footprint.perimeter_cells() {
        if cell != only_cell {
            map.set_blocked(cell, true);
        }
    }
    let guard = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        map.cell_center(only_cell),
        UnitKind::Guard,
        unit_spec(UnitKind::Guard).speed,
    );
    let guard_position = world.get::<SimPosition>(guard).unwrap().current;

    assert_eq!(
        validate_placement(&world, &map, TeamId(1), BuildingKind::Wall, anchor),
        Ok(footprint),
        "the floor must not reject a footprint whose only perimeter cell is unit-occupied"
    );

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Wall,
            anchor,
        },
    );
    assert_eq!(result.reject, None, "placement rejected: {result:?}");
    let site = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("site registered");
    assert_eq!(
        world
            .get::<Building>(site)
            .unwrap()
            .construction
            .progress_seconds,
        0.0
    );
    assert!(
        assigned_builders(&world, BuildingId(10)).is_empty(),
        "a non-eligible occupant still reserves the only approach cell"
    );
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    assert!(world.get::<MoveOrder>(worker).is_none());
    assert_eq!(
        world.get::<SimPosition>(guard).unwrap().current,
        guard_position,
        "the occupying unit is left untouched"
    );
}

#[test]
fn placement_waits_when_displacement_claims_the_only_approach_cell() {
    let (mut world, mut map, worker) = setup_build_test();
    let anchor = GridPos::new(20, 20);
    let only_slot = GridPos::new(19, 19);

    // Explore the future footprint from close range, then step north: the
    // footprint stays explored while its anchor leaves current vision, so
    // the hidden occupant never surfaces to validation.
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(20.5, 21.5)));
    reveal(&mut world, &map);
    assert!(explored_by(&world, TeamId(1), anchor));
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(19.5, 9.5)));
    refresh_visibility(&mut world, &map);
    assert!(explored_by(&world, TeamId(1), anchor));
    assert!(!visible_to(&world, TeamId(1), anchor));
    assert!(visible_to(&world, TeamId(1), only_slot));

    // Leave exactly one approach cell walkable; a hidden enemy stands on the
    // anchor and will be displaced onto that cell.
    for cell in Footprint::new(anchor, 1, 1).perimeter_cells() {
        if cell != only_slot {
            map.set_blocked(cell, true);
        }
    }
    let enemy = spawn_unit(
        &mut world,
        UnitId(9),
        TeamId(2),
        map.cell_center(anchor),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    refresh_visibility(&mut world, &map);
    assert!(!visible_to(&world, TeamId(1), anchor));

    world.entity_mut(worker).insert(WorkerTask::Gathering {
        source: ResourceId(7),
    });
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Wall,
            anchor,
        },
    );
    assert_eq!(result.reject, None, "placement rejected: {result:?}");

    let site = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("site registered");
    assert!(!world.get::<Building>(site).unwrap().construction.complete);
    assert_eq!(
        map.world_to_cell(world.get::<SimPosition>(enemy).unwrap().current),
        only_slot,
        "the hidden occupant is displaced onto the only approach cell"
    );
    assert_eq!(
        world.get::<WorkerTask>(worker),
        Some(&WorkerTask::Gathering {
            source: ResourceId(7)
        }),
        "a site with no free slot must not drop the gathering worker to Idle"
    );
    assert!(
        !matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::ToConstruction { .. })
        ),
        "the visible occupant's cell must not be handed to a builder"
    );
    assert_eq!(
        world
            .get::<Building>(site)
            .unwrap()
            .construction
            .progress_seconds,
        0.0,
        "the waiting site gets no progress"
    );
}

/// Review round 1, finding 2: the assignment seed includes the candidate's
/// own cell, and the helper releases it exactly once, so another worker's
/// goal at the same cell keeps the slot reserved.
#[test]
fn resume_cannot_double_book_a_slot_another_worker_claims() {
    let (mut world, mut map, walker) = setup_build_test();
    let placed = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(13, 10),
        },
    );
    assert_eq!(placed.reject, None, "placement rejected: {placed:?}");
    let footprint = Footprint::new(GridPos::new(13, 10), 2, 2);
    let claimed = world.get::<MoveOrder>(walker).expect("walker route").goal;
    assert!(footprint.is_immediately_adjacent(claimed));
    for cell in footprint.perimeter_cells() {
        if cell != claimed {
            map.set_blocked(cell, true);
        }
    }

    // Another worker stands on the only slot while the first is still
    // walking there; its current cell and the walker's goal are two
    // references to the same reservation.
    let other = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        map.cell_center(claimed),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world
        .entity_mut(other)
        .insert((Carry::Empty, GatherProgress::default(), WorkerTask::Idle));

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(2)],
            building: BuildingId(10),
        },
    );
    assert_eq!(
        result.rejected_units,
        vec![(UnitId(2), RejectReason::Crowded)],
        "the walker's claimed slot must stay reserved"
    );
    assert_eq!(result.reject, None);
    assert_eq!(world.get::<WorkerTask>(other), Some(&WorkerTask::Idle));
    assert!(world.get::<MoveOrder>(other).is_none());
    assert!(matches!(
        world.get::<WorkerTask>(walker),
        Some(WorkerTask::ToConstruction {
            building: BuildingId(10),
            ..
        })
    ));
    assert_eq!(world.get::<MoveOrder>(walker).unwrap().goal, claimed);
}

/// The bridge's HUD census is the same task-derived count the tick uses:
/// assigned includes workers still walking to the site, working counts only
/// arrived same-team workers, and foreign or other-site tasks never count.
#[test]
fn builder_counts_split_assigned_and_working_like_the_tick() {
    let (mut world, map, worker) = setup_build_test();
    let footprint = Footprint::new(GridPos::new(13, 10), 2, 2);
    let perimeter = footprint.perimeter_cells();
    let site = world
        .spawn((
            Building {
                id: BuildingId(10),
                team: TeamId(1),
                kind: BuildingKind::Bunkhouse,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete: false,
                },
            },
            footprint,
        ))
        .id();
    world
        .get_resource_or_insert_with(BuildingIndex::default)
        .insert(BuildingId(10), site);

    world.entity_mut(worker).insert(WorkerTask::ToConstruction {
        building: BuildingId(10),
        slot: perimeter[0],
        resume: None,
    });
    let arrived = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        map.cell_center(perimeter[1]),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world.entity_mut(arrived).insert((
        Carry::Empty,
        GatherProgress::default(),
        WorkerTask::Constructing {
            building: BuildingId(10),
            resume: None,
        },
    ));
    let foreign = spawn_unit(
        &mut world,
        UnitId(3),
        TeamId(2),
        map.cell_center(perimeter[2]),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world.entity_mut(foreign).insert((
        Carry::Empty,
        GatherProgress::default(),
        WorkerTask::Constructing {
            building: BuildingId(10),
            resume: None,
        },
    ));

    assert_eq!(
        builder_counts(&mut world, TeamId(1), BuildingId(10)),
        (2, 1)
    );
    assert_eq!(
        builder_counts(&mut world, TeamId(1), BuildingId(11)),
        (0, 0)
    );
    assert_eq!(
        builder_counts(&mut world, TeamId(2), BuildingId(10)),
        (1, 1)
    );
}

/// Review round 1, finding 3: the census counts only live same-team workers,
/// so foreign tasks and task-only entities consume neither progress nor
/// capacity.
#[test]
fn foreign_construction_tasks_consume_neither_progress_nor_capacity() {
    let (mut world, mut map, _) = setup_build_test();
    let footprint = Footprint::new(GridPos::new(13, 10), 2, 2);
    let perimeter = footprint.perimeter_cells();
    let site = world
        .spawn((
            Building {
                id: BuildingId(10),
                team: TeamId(1),
                kind: BuildingKind::Bunkhouse,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete: false,
                },
            },
            footprint,
        ))
        .id();
    world
        .get_resource_or_insert_with(BuildingIndex::default)
        .insert(BuildingId(10), site);

    // One foreign working task, four foreign en-route tasks, and one
    // task-only entity with no `Unit`: none may advance or fill the site.
    let foreign_worker = spawn_unit(
        &mut world,
        UnitId(50),
        TeamId(2),
        map.cell_center(perimeter[0]),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world.entity_mut(foreign_worker).insert((
        Carry::Empty,
        GatherProgress::default(),
        WorkerTask::Constructing {
            building: BuildingId(10),
            resume: None,
        },
    ));
    for (index, slot) in perimeter.iter().enumerate().skip(1).take(4) {
        let foreign = spawn_unit(
            &mut world,
            UnitId(50 + index as u32),
            TeamId(2),
            map.cell_center(*slot),
            UnitKind::Worker,
            unit_spec(UnitKind::Worker).speed,
        );
        world.entity_mut(foreign).insert((
            Carry::Empty,
            GatherProgress::default(),
            WorkerTask::ToConstruction {
                building: BuildingId(10),
                slot: *slot,
                resume: None,
            },
        ));
    }
    world.spawn(WorkerTask::Constructing {
        building: BuildingId(10),
        resume: None,
    });

    step_construction(&mut world, &map, SIM_STEP_SECONDS);

    let state = world.get::<Building>(site).unwrap().construction;
    assert_eq!(
        state.progress_seconds, 0.0,
        "foreign tasks must not advance a Team-1 site"
    );
    assert!(!state.complete);

    // Team-1 capacity is untouched: a legitimate resume still fits.
    let ally = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(2.5, 2.5),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world
        .entity_mut(ally)
        .insert((Carry::Empty, GatherProgress::default(), WorkerTask::Idle));
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(2)],
            building: BuildingId(10),
        },
    );
    assert_eq!(
        result.reject, None,
        "foreign tasks must not fill Team-1 capacity: {result:?}"
    );
    assert!(matches!(
        world.get::<WorkerTask>(ally),
        Some(WorkerTask::ToConstruction {
            building: BuildingId(10),
            ..
        })
    ));
}

/// Review round 2, finding 4: a retargeted construction worker must be
/// reassigned against the committed map. With only one post-claim approach
/// cell left, exactly one builder keeps a walkable slot/goal with a route
/// clear of the new footprint; the other falls back to Idle.
#[test]
fn retargeted_construction_goals_use_the_committed_map() {
    let (mut world, mut map, _) = setup_build_test();
    let enemy_anchor = GridPos::new(22, 20);
    let enemy_footprint = Footprint::new(enemy_anchor, 2, 2);
    let free = GridPos::new(21, 19);
    let new_footprint = Footprint::new(GridPos::new(20, 20), 2, 2);
    let site = world
        .spawn((
            Building {
                id: BuildingId(50),
                team: TeamId(2),
                kind: BuildingKind::Bunkhouse,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete: false,
                },
            },
            enemy_footprint,
        ))
        .id();
    world
        .get_resource_or_insert_with(BuildingIndex::default)
        .insert(BuildingId(50), site);
    // Only (21,19) survives outside the future Team-1 footprint; the two
    // builders' current goals (21,20)/(21,21) sit under it but stay walkable
    // until the claim, as placement validation requires.
    for cell in enemy_footprint
        .cells()
        .into_iter()
        .chain(enemy_footprint.perimeter_cells())
    {
        if cell != free && !new_footprint.cells().contains(&cell) {
            map.set_blocked(cell, true);
        }
    }
    for (index, slot) in [(0_u32, GridPos::new(21, 20)), (1, GridPos::new(21, 21))] {
        let worker = spawn_unit(
            &mut world,
            UnitId(50 + index),
            TeamId(2),
            Vec2::new(30.5, 30.5 + index as f32),
            UnitKind::Worker,
            unit_spec(UnitKind::Worker).speed,
        );
        world.entity_mut(worker).insert((
            Carry::Empty,
            GatherProgress::default(),
            WorkerTask::ToConstruction {
                building: BuildingId(50),
                slot,
                resume: None,
            },
            MoveOrder {
                waypoints: vec![map.cell_center(slot)],
                next: 0,
                goal: slot,
                map_revision: map.revision(),
                last_failed_replan: None,
                confine: None,
            },
        ));
    }

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(20, 20),
        },
    );
    assert_eq!(result.reject, None, "placement rejected: {result:?}");

    // The committed map blocks the old goals, so the lower UnitId takes the
    // only reachable approach cell and the other worker falls back.
    let assigned: Vec<(UnitId, GridPos)> = world
        .resource::<UnitIndex>()
        .iter()
        .filter_map(|(id, entity)| match world.get::<WorkerTask>(*entity) {
            Some(WorkerTask::ToConstruction {
                building: BuildingId(50),
                slot,
                ..
            }) => Some((*id, *slot)),
            _ => None,
        })
        .collect();
    assert_eq!(
        assigned,
        vec![(UnitId(50), free)],
        "exactly one committed-map slot is assignable"
    );
    assert!(
        map.is_walkable(free),
        "the assigned slot is walkable after the claim"
    );
    let winner = world
        .resource::<UnitIndex>()
        .entity(UnitId(50))
        .expect("winner indexed");
    let WorkerTask::ToConstruction { slot, .. } = world.get::<WorkerTask>(winner).unwrap() else {
        panic!("winner must stay tasked to the site");
    };
    let order = world
        .get::<MoveOrder>(winner)
        .expect("winner gets a fresh route");
    assert_eq!(order.goal, *slot, "route goal and task slot must agree");
    assert!(map.is_walkable(order.goal));
    for point in &order.waypoints {
        let cell = map.world_to_cell(*point);
        assert!(
            map.is_walkable(cell),
            "route waypoint {cell:?} must be walkable on the committed map"
        );
        assert!(
            !new_footprint.cells().contains(&cell),
            "route waypoint {cell:?} must not cross the new footprint"
        );
    }

    let loser = world
        .resource::<UnitIndex>()
        .entity(UnitId(51))
        .expect("loser indexed");
    assert_eq!(
        world.get::<WorkerTask>(loser),
        Some(&WorkerTask::Idle),
        "a worker with no valid post-claim slot falls back to Idle"
    );
    assert!(world.get::<MoveOrder>(loser).is_none());
}

#[test]
fn resume_construction_reject_codes_are_deterministic() {
    let (mut world, mut map, worker, building) = setup_active_builder();

    // A non-worker worker cannot resume.
    spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(8.5, 8.5),
        UnitKind::Guard,
        6.0,
    );
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(2)],
            building: BuildingId(10),
        },
    );
    assert_eq!(
        result.rejected_units,
        vec![(UnitId(2), RejectReason::NotWorker)]
    );
    assert_eq!(result.reject, None);

    // A building owned by another team cannot be resumed.
    let enemy_site = world
        .spawn((
            Building {
                id: BuildingId(11),
                team: TeamId(2),
                kind: BuildingKind::Bunkhouse,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete: false,
                },
            },
            Footprint::new(GridPos::new(20, 20), 2, 2),
        ))
        .id();
    world
        .get_resource_or_insert_with(BuildingIndex::default)
        .insert(BuildingId(11), enemy_site);
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(1), UnitId(2)],
            building: BuildingId(11),
        },
    );
    assert_eq!(result.reject, Some(RejectReason::NotOwned));
    assert!(
        result.accepted_units.is_empty() && result.rejected_units.is_empty(),
        "an invalid target is one command-level reject, never per-unit: {result:?}"
    );

    // An unknown building id rejects without touching the builder.
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(1)],
            building: BuildingId(999),
        },
    );
    assert_eq!(result.reject, Some(RejectReason::BuildingMissing));
    assert!(
        matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::Constructing { .. })
        ),
        "every rejection leaves the active builder untouched"
    );

    // Once the site completes, resuming it is locked.
    for _ in 0..400 {
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
    }
    assert!(
        world
            .get::<Building>(building)
            .unwrap()
            .construction
            .complete,
        "the actively built Bunkhouse should finish within 20 simulated seconds"
    );
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(1)],
            building: BuildingId(10),
        },
    );
    assert_eq!(result.reject, Some(RejectReason::Locked));
}

#[test]
fn placed_buildings_start_at_full_catalogue_health() {
    let (mut world, mut map, _) = setup_build_test();

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(13, 10),
        },
    );
    assert!(result.reject.is_none(), "placement rejected: {result:?}");
    let building = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(10))
        .expect("allocated building registered");

    // Sites use full owning-building health from placement; construction
    // progress does not scale it.
    let health = world.get::<Health>(building).expect("building health");
    assert_eq!(
        health,
        &Health {
            current: 250,
            max: 250
        }
    );
}

/// Spawns a hidden enemy worker (no team-1 vision where it stands) with an
/// optional initial task/order, plus its own incomplete site at `anchor`.
fn hidden_enemy_worker_with_site(
    world: &mut World,
    _map: &mut GridMap,
    site_anchor: GridPos,
    task: WorkerTask,
    order: Option<MoveOrder>,
) -> Entity {
    let worker = spawn_unit(
        world,
        UnitId(5),
        TeamId(2),
        Vec2::new(30.5, 30.5),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    let site_footprint = Footprint::new(site_anchor, 2, 2);
    let site = world
        .spawn((
            Building {
                id: BuildingId(50),
                team: TeamId(2),
                kind: BuildingKind::Bunkhouse,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete: false,
                },
            },
            site_footprint,
        ))
        .id();
    world
        .get_resource_or_insert_with(BuildingIndex::default)
        .insert(BuildingId(50), site);
    world
        .entity_mut(worker)
        .insert((Carry::Empty, GatherProgress::default(), task));
    if let Some(order) = order {
        world.entity_mut(worker).insert(order);
    }
    worker
}

/// Review item: a hidden enemy worker whose route ends inside an accepted
/// footprint must not be lost forever. The paired task slot retargets with
/// the goal onto the site's perimeter, so arrival can fire again and the
/// worker reaches `Constructing`.
#[test]
fn placement_retargets_a_hidden_workers_task_slot_off_the_footprint() {
    let (mut world, mut map, worker) = setup_build_test();
    // Walk the builder over the future anchor first so the ground is
    // explored, then park it far away: the anchor must be explored fog, not
    // current vision, or the placement would honestly see the enemy goal.
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(13.5, 10.5)));
    reveal(&mut world, &map);
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(4.5, 40.5)));
    refresh_visibility(&mut world, &map);
    assert!(explored_by(&world, TeamId(1), GridPos::new(13, 10)));
    assert!(!crate::visibility::visible_to(
        &world,
        TeamId(1),
        GridPos::new(14, 11)
    ));

    // The enemy site at (15,10) has its 2x2 footprint beside the placement;
    // the worker's approach slot (14,10) is on that site's perimeter AND
    // inside the Bunkhouse footprint about to block (13..14, 10..11).
    let site_footprint = Footprint::new(GridPos::new(15, 10), 2, 2);
    let slot = GridPos::new(14, 10);
    let revision = map.revision();
    let route = vec![map.cell_center(slot)];
    let worker = hidden_enemy_worker_with_site(
        &mut world,
        &mut map,
        GridPos::new(15, 10),
        WorkerTask::ToConstruction {
            building: BuildingId(50),
            slot,
            resume: None,
        },
        Some(MoveOrder {
            waypoints: route,
            next: 0,
            goal: slot,
            map_revision: revision,
            last_failed_replan: None,
            confine: None,
        }),
    );
    assert!(site_footprint.is_immediately_adjacent(slot));

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(13, 10),
        },
    );
    assert!(result.reject.is_none(), "placement rejected: {result:?}");

    let bunkhouse_cells = Footprint::new(GridPos::new(13, 10), 2, 2).cells();
    let WorkerTask::ToConstruction { slot: new_slot, .. } =
        world.get::<WorkerTask>(worker).unwrap().clone()
    else {
        panic!("the hidden worker must stay tasked toward its site");
    };
    let goal = world.get::<MoveOrder>(worker).unwrap().goal;
    assert_eq!(
        goal, new_slot,
        "the retargeted goal and task slot must stay in lockstep"
    );
    assert!(
        !bunkhouse_cells.contains(&new_slot),
        "the task slot must leave the blocked footprint"
    );
    assert!(
        site_footprint.is_immediately_adjacent(new_slot),
        "the retargeted slot stays on the site's perimeter: {new_slot:?}"
    );

    // The worker walks and counts as arrived again — no more lost-for-the-
    // match worker or stalled site.
    for _ in 0..600 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
        if matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::Constructing { .. })
        ) {
            break;
        }
    }
    assert!(
        matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::Constructing {
                building: BuildingId(50),
                ..
            })
        ),
        "the retargeted worker must reach Constructing again"
    );
}

/// Review item: a hidden worker teleported off its construction site by a
/// later placement is rerouted to a fresh adjacent slot instead of building
/// from up to seven cells away.
#[test]
fn displacement_reroutes_a_constructing_worker_to_an_adjacent_slot() {
    let (mut world, mut map, worker) = setup_build_test();
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(13.5, 10.5)));
    reveal(&mut world, &map);
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(4.5, 40.5)));
    refresh_visibility(&mut world, &map);

    // The enemy worker is mid-build, standing on its site's perimeter cell
    // (14,10) — inside the footprint about to block.
    let worker = hidden_enemy_worker_with_site(
        &mut world,
        &mut map,
        GridPos::new(15, 10),
        WorkerTask::Constructing {
            building: BuildingId(50),
            resume: None,
        },
        None,
    );
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(14.5, 10.5)));
    let site_entity = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(50))
        .unwrap();
    world
        .get_mut::<Building>(site_entity)
        .unwrap()
        .construction
        .progress_seconds = 3.0;

    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor: GridPos::new(13, 10),
        },
    );
    assert!(result.reject.is_none(), "placement rejected: {result:?}");

    let WorkerTask::ToConstruction { slot, .. } = world.get::<WorkerTask>(worker).unwrap().clone()
    else {
        panic!(
            "a displaced builder must walk back, not keep Constructing from afar: {:?}",
            world.get::<WorkerTask>(worker)
        );
    };
    let site_footprint = Footprint::new(GridPos::new(15, 10), 2, 2);
    assert!(
        site_footprint.is_immediately_adjacent(slot),
        "the fresh slot is on the site's perimeter: {slot:?}"
    );
    assert!(
        world.get::<MoveOrder>(worker).is_some(),
        "the reroute installs a real route"
    );

    // While walking back, construction does not advance.
    let before = world
        .get::<Building>(site_entity)
        .unwrap()
        .construction
        .progress_seconds;
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    let after = world
        .get::<Building>(site_entity)
        .unwrap()
        .construction
        .progress_seconds;
    assert_eq!(before, after, "no building from a distance");
}

/// Review item: resume on a hidden enemy building must answer
/// `BuildingMissing` exactly like an absent id, so probing ids cannot map
/// hidden enemy construction; a *visible* enemy site stays `NotOwned`.
#[test]
fn resume_on_a_hidden_enemy_building_answers_building_missing() {
    let (mut world, mut map, _) = setup_build_test();
    reveal(&mut world, &map);
    let enemy_site = world
        .spawn((
            Building {
                id: BuildingId(60),
                team: TeamId(2),
                kind: BuildingKind::Bunkhouse,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete: false,
                },
            },
            Footprint::new(GridPos::new(40, 40), 2, 2),
        ))
        .id();
    world
        .get_resource_or_insert_with(BuildingIndex::default)
        .insert(BuildingId(60), enemy_site);
    refresh_visibility(&mut world, &map);
    assert!(
        !crate::visibility::visible_to(&world, TeamId(1), GridPos::new(40, 40)),
        "premise: the enemy site starts hidden"
    );

    let hidden = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(1)],
            building: BuildingId(60),
        },
    );
    assert_eq!(hidden.reject, Some(RejectReason::BuildingMissing));

    // A genuinely seen enemy site stays honest.
    world
        .entity_mut(world.resource::<UnitIndex>().entity(UnitId(1)).unwrap())
        .insert(SimPosition::new(Vec2::new(40.5, 43.5)));
    refresh_visibility(&mut world, &map);
    assert!(crate::visibility::visible_to(
        &world,
        TeamId(1),
        GridPos::new(40, 40)
    ));
    let visible = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(1)],
            building: BuildingId(60),
        },
    );
    assert_eq!(visible.reject, Some(RejectReason::NotOwned));
}

/// Cold surface efficiency never touches construction: one Constructing
/// builder advances exactly real time under a freezing HeatState.
#[test]
fn cold_surface_efficiency_does_not_slow_construction() {
    let (mut world, map, _builder, building) = setup_active_builder();
    world.insert_resource(HeatState {
        supply: 0,
        demand: 4,
        ..HeatState::default()
    });

    let start = world
        .get::<Building>(building)
        .unwrap()
        .construction
        .progress_seconds;
    for _ in 0..40 {
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
    }
    let end = world
        .get::<Building>(building)
        .unwrap()
        .construction
        .progress_seconds;
    let expected = 40.0 * SIM_STEP_SECONDS;
    assert!(
        (end - start - expected).abs() < 1e-3,
        "cold construction advanced {start} → {end}, expected unscaled {expected}"
    );
}

#[test]
fn authored_gun_turret_is_combat_ready_and_fires() {
    let (mut world, mut map, _worker) = setup_build_test();

    let id = spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::GunTurret,
        GridPos::new(13, 10),
    );
    assert_eq!(id, BuildingId(10));
    let entity = world
        .resource::<BuildingIndex>()
        .entity(id)
        .expect("authored turret is indexed");
    let building = world.get::<Building>(entity).unwrap();
    assert_eq!(building.id, id);
    assert_eq!(building.team, TeamId(1));
    assert_eq!(building.kind, BuildingKind::GunTurret);
    assert!(building.construction.complete);
    let spec = building_spec(BuildingKind::GunTurret);
    assert_eq!(
        world.get::<Footprint>(entity),
        Some(&Footprint::new(
            GridPos::new(13, 10),
            spec.width,
            spec.height
        ))
    );
    assert_eq!(
        world.get::<Health>(entity),
        Some(&Health {
            current: spec.max_health,
            max: spec.max_health,
        })
    );
    assert_eq!(
        world.get::<AttackCooldown>(entity),
        Some(&AttackCooldown::default()),
        "a completed tower without its cooldown can never fire"
    );

    let swarmer = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(17.5, 11.5),
        UnitKind::Swarmer,
        unit_spec(UnitKind::Swarmer).speed,
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        world.get::<Health>(swarmer).unwrap().current,
        40 - 10,
        "10 base damage must land; the Swarmer is not the counter target"
    );
    assert!(
        world
            .resource::<CombatEvents>()
            .0
            .iter()
            .any(|event| event.attacker == CombatTarget::Building(id)),
        "the authored turret must record a real strike"
    );
}

#[test]
fn authored_research_center_grants_dropoff_and_queue() {
    let (mut world, mut map, _worker) = setup_build_test();

    let id = spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::ResearchCenter,
        GridPos::new(30, 30),
    );
    let entity = world
        .resource::<BuildingIndex>()
        .entity(id)
        .expect("authored core is indexed");
    assert!(world.get::<Building>(entity).unwrap().construction.complete);
    assert_eq!(
        world.get::<Dropoff>(entity),
        Some(&Dropoff { team: TeamId(1) }),
        "an authored core must accept deposits like the seeded one"
    );
    assert!(
        world.get::<ProductionQueue>(entity).is_some(),
        "the Research Center is a producer and owns its queue"
    );
    assert!(world.get::<AttackCooldown>(entity).is_none());
}

#[test]
fn authored_gate_reserves_its_cell_and_passes_only_team_one() {
    let (mut world, mut map, _worker) = setup_build_test();
    let revision = map.revision();
    let anchor = GridPos::new(13, 10);

    let id = spawn_completed_building(&mut world, &mut map, TeamId(1), BuildingKind::Gate, anchor);
    assert!(
        !map.is_walkable(anchor),
        "the Gate cell still reserves ground"
    );
    assert!(
        map.is_traversable_for(TeamId(1), anchor),
        "Team 1 must pass its own Gate"
    );
    assert!(
        !map.is_traversable_for(TeamId(2), anchor),
        "Team 2 must never pass a human Gate"
    );
    assert_eq!(map.revision(), revision + 1);

    let entity = world.resource::<BuildingIndex>().entity(id).unwrap();
    assert!(world.get::<Building>(entity).unwrap().construction.complete);
    assert!(world.get::<Dropoff>(entity).is_none());
    assert!(world.get::<AttackCooldown>(entity).is_none());
    assert!(world.get::<ProductionQueue>(entity).is_none());
}

#[test]
fn authored_buildings_block_footprints_hold_unique_ids_and_grant_by_kind() {
    let (mut world, mut map, _worker) = setup_build_test();

    let wall = spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::Wall,
        GridPos::new(13, 10),
    );
    let depot = spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::Depot,
        GridPos::new(20, 10),
    );
    let barracks = spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::Barracks,
        GridPos::new(30, 10),
    );
    assert_eq!(wall, BuildingId(10));
    assert_eq!(depot, BuildingId(11));
    assert_eq!(barracks, BuildingId(12));

    assert!(!map.is_walkable(GridPos::new(13, 10)));
    for cell in Footprint::new(GridPos::new(20, 10), 2, 2).cells() {
        assert!(
            !map.is_walkable(cell),
            "Depot cell {cell:?} stayed walkable"
        );
    }
    for cell in Footprint::new(GridPos::new(30, 10), 3, 3).cells() {
        assert!(
            !map.is_walkable(cell),
            "Barracks cell {cell:?} stayed walkable"
        );
    }

    let index = world.resource::<BuildingIndex>();
    let depot_entity = index.entity(depot).expect("Depot is indexed");
    assert_eq!(
        world.get::<Dropoff>(depot_entity),
        Some(&Dropoff { team: TeamId(1) }),
        "the Depot grant is the same one construction issues"
    );
    assert!(world.get::<ProductionQueue>(depot_entity).is_none());
    let barracks_entity = index.entity(barracks).expect("Barracks is indexed");
    let queue = world
        .get::<ProductionQueue>(barracks_entity)
        .expect("a completed producer owns its queue");
    assert!(queue.jobs.is_empty());
    assert!(world.get::<Dropoff>(barracks_entity).is_none());
    let wall_entity = index.entity(wall).expect("Wall is indexed");
    assert!(world.get::<Dropoff>(wall_entity).is_none());
    assert!(world.get::<AttackCooldown>(wall_entity).is_none());
    assert!(world.get::<ProductionQueue>(wall_entity).is_none());
}

#[test]
#[should_panic(expected = "legal and unoccupied")]
fn authored_building_panics_on_an_occupied_cell() {
    let (mut world, mut map, _worker) = setup_build_test();
    map.set_blocked(GridPos::new(14, 11), true);
    spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::Bunkhouse,
        GridPos::new(13, 10),
    );
}

#[test]
#[should_panic(expected = "legal and unoccupied")]
fn authored_building_panics_over_a_live_unit_cell() {
    let (mut world, mut map, _worker) = setup_build_test();
    spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::Depot,
        GridPos::new(10, 10),
    );
}

#[test]
fn authored_building_rejected_over_a_unit_changes_nothing() {
    let (mut world, mut map, _worker) = setup_build_test();
    let next_building = world.resource::<IdAllocator>().next_building;
    let revision = map.revision();

    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        spawn_completed_building(
            &mut world,
            &mut map,
            TeamId(1),
            BuildingKind::Depot,
            GridPos::new(10, 10),
        );
    }));

    assert!(result.is_err(), "the live-unit overlap must reject");
    assert_eq!(world.resource::<IdAllocator>().next_building, next_building);
    assert_eq!(map.revision(), revision);
    let spec = building_spec(BuildingKind::Depot);
    for cell in Footprint::new(GridPos::new(10, 10), spec.width, spec.height).cells() {
        assert!(map.is_walkable(cell), "rejected footprint blocked {cell:?}");
    }
    assert_eq!(
        world
            .get_resource::<BuildingIndex>()
            .map_or(0, |index| index.iter().count()),
        0,
        "the rejected call registered a building"
    );
}

#[test]
fn authored_building_without_unit_index_checks_static_occupancy_only() {
    let mut world = World::new();
    world.insert_resource(IdAllocator::new(10, 10, 10));
    let mut map = GridMap::new(64, 64);

    let id = spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::Wall,
        GridPos::new(9, 9),
    );
    assert_eq!(id, BuildingId(10));
    assert!(!map.is_walkable(GridPos::new(9, 9)));
}

#[test]
#[should_panic(expected = "legal and unoccupied")]
fn authored_building_panics_on_an_out_of_bounds_cell() {
    let (mut world, mut map, _worker) = setup_build_test();
    spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::Bunkhouse,
        GridPos::new(63, 63),
    );
}

// ---- Task 4: lifecycle release and the idle sweep ----------------------

/// Spawns an incomplete site directly and claims its footprint on the map.
/// Direct seeding keeps release/sweep tests free of placement staffing.
fn spawn_incomplete_site(
    world: &mut World,
    map: &mut GridMap,
    id: BuildingId,
    kind: BuildingKind,
    anchor: GridPos,
) -> Entity {
    let spec = building_spec(kind);
    let footprint = Footprint::new(anchor, spec.width, spec.height);
    for cell in footprint.cells() {
        map.set_blocked(cell, true);
    }
    let entity = world
        .spawn((
            Building {
                id,
                team: TeamId(1),
                kind,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete: false,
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

/// Spawns a live gatherable source and blocks its 1×1 cell, like placement.
fn spawn_test_source(
    world: &mut World,
    map: &mut GridMap,
    id: ResourceId,
    kind: ResourceKind,
    cell: GridPos,
    amount: u32,
) -> Entity {
    map.set_blocked(cell, true);
    let entity = world
        .spawn((
            ResourceSource {
                id,
                kind,
                remaining: amount,
            },
            Footprint::new(cell, 1, 1),
        ))
        .id();
    world
        .get_resource_or_insert_with(ResourceIndex::default)
        .insert(id, entity);
    entity
}

/// Leaves exactly one walkable approach cell on a 1×1 footprint — the
/// single-slot target shared releases and the sweep race for.
fn leave_one_approach_cell(map: &mut GridMap, anchor: GridPos) -> GridPos {
    let perimeter = Footprint::new(anchor, 1, 1).perimeter_cells();
    let only = perimeter[0];
    for cell in perimeter {
        if cell != only {
            map.set_blocked(cell, true);
        }
    }
    only
}

/// Walls the worker into its current cell. Returns the sealed ring so a test
/// can open the map again on a later tick.
fn seal_worker_in(world: &World, map: &mut GridMap, worker: Entity) -> Vec<GridPos> {
    let cell = map.world_to_cell(world.get::<SimPosition>(worker).unwrap().current);
    let mut sealed = Vec::new();
    for dy in -1..=1 {
        for dx in -1..=1 {
            if dx == 0 && dy == 0 {
                continue;
            }
            let ring_cell = GridPos::new(cell.x + dx, cell.y + dy);
            map.set_blocked(ring_cell, true);
            sealed.push(ring_cell);
        }
    }
    sealed
}

/// Records every `Dropoff` grant so a destroyed grant-bearing site can prove
/// the completion path never ran before despawn.
#[derive(Resource, Default)]
struct GrantLog(Vec<Entity>);

/// A destroyed grant-bearing site is gone from the index, despawned, and never
/// runs the completion grant. Every affected assignment — arrived or walking,
/// even a later worker's live goal on the only slot the surviving site can
/// offer — is captured and cleared before the shared reservation map is
/// seeded, so the lowest id takes that slot and the old orders disappear.
#[test]
fn destruction_releases_builders_to_site_source_and_idle_in_unit_id_order() {
    let (mut world, mut map, arrived) = setup_build_test();
    world.insert_resource(GrantLog::default());
    world.add_observer(|add: On<Add, Dropoff>, mut log: ResMut<GrantLog>| {
        log.0.push(add.entity);
    });

    // The destroyed site is a Depot: completion would grant a Dropoff, so the
    // observer above proves destruction never runs the grant.
    let destroyed = spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(50),
        BuildingKind::Depot,
        GridPos::new(20, 20),
    );
    let surviving = spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(51),
        BuildingKind::Depot,
        GridPos::new(23, 20),
    );
    // (22,20) is on both footprints' perimeter and is the surviving site's
    // only approach cell.
    let shared_slot = GridPos::new(22, 20);
    let surviving_footprint = Footprint::new(GridPos::new(23, 20), 2, 2);
    for cell in surviving_footprint.perimeter_cells() {
        if cell != shared_slot {
            map.set_blocked(cell, true);
        }
    }
    spawn_test_source(
        &mut world,
        &mut map,
        ResourceId(1),
        ResourceKind::Food,
        GridPos::new(50, 50),
        40,
    );
    let source_slot = leave_one_approach_cell(&mut map, GridPos::new(50, 50));

    // The lowest id already arrived on the destroyed site's west perimeter.
    world.entity_mut(arrived).insert((
        SimPosition::new(map.cell_center(GridPos::new(19, 20))),
        WorkerTask::Constructing {
            building: BuildingId(50),
            resume: None,
        },
    ));

    // ECS insertion order deliberately differs from UnitId order. Worker 9 is
    // a later id whose live old order claims the only cell the first release
    // could otherwise take; worker 2 is walking to another old goal.
    for (id, slot, resume, order) in [
        (9u32, shared_slot, None, Some(shared_slot)),
        (5, GridPos::new(19, 22), Some(ResourceId(1)), None),
        (7, GridPos::new(21, 22), None, None),
        (3, GridPos::new(19, 21), Some(ResourceId(1)), None),
        (2, GridPos::new(20, 19), None, Some(GridPos::new(20, 19))),
    ] {
        let entity = spawn_test_worker(
            &mut world,
            id,
            Vec2::new(10.5 + id as f32, 20.5),
            WorkerTask::ToConstruction {
                building: BuildingId(50),
                slot,
                resume,
            },
        );
        if let Some(goal) = order {
            world.entity_mut(entity).insert(MoveOrder {
                waypoints: vec![map.cell_center(goal)],
                next: 0,
                goal,
                map_revision: map.revision(),
                last_failed_replan: None,
                confine: None,
            });
        }
    }

    destroy_building(&mut world, &mut map, destroyed);

    assert!(
        world.get_entity(destroyed).is_err(),
        "the destroyed site entity is despawned before any release"
    );
    assert!(
        world
            .resource::<BuildingIndex>()
            .entity(BuildingId(50))
            .is_none(),
        "a destroyed site leaves the stable index before any release"
    );
    for cell in Footprint::new(GridPos::new(20, 20), 2, 2).cells() {
        assert!(
            map.is_walkable(cell),
            "the destroyed footprint {cell:?} is free ground before any release"
        );
    }

    let task = |id: u32| {
        world
            .resource::<UnitIndex>()
            .entity(UnitId(id))
            .and_then(|entity| world.get::<WorkerTask>(entity).cloned())
    };
    assert!(
        matches!(
            task(1),
            Some(WorkerTask::ToConstruction { building, slot, .. })
                if building == BuildingId(51) && slot == shared_slot
        ),
        "the arrived lowest UnitId takes the later worker's old goal slot: {:?}",
        task(1)
    );
    let winner = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    assert_eq!(
        world.get::<MoveOrder>(winner).map(|order| order.goal),
        Some(shared_slot),
        "the winning route targets the shared slot"
    );
    assert!(
        matches!(
            task(3),
            Some(WorkerTask::ToSource { source, slot })
                if source == ResourceId(1) && slot == source_slot
        ),
        "the next builder returns to its remembered source: {:?}",
        task(3)
    );
    for id in [2, 5, 7, 9] {
        assert_eq!(
            task(id),
            Some(WorkerTask::Idle),
            "a worker with no free slot or source idles: {id}"
        );
        let entity = world.resource::<UnitIndex>().entity(UnitId(id)).unwrap();
        assert!(
            world.get::<MoveOrder>(entity).is_none(),
            "worker {id}'s old order must be cleared before the batch releases"
        );
    }
    assert_eq!(assigned_builders(&world, BuildingId(51)), vec![UnitId(1)]);
    assert_eq!(
        assigned_builders(&world, BuildingId(50)),
        Vec::<UnitId>::new()
    );
    let grants = world.resource::<GrantLog>();
    assert!(
        !grants.0.contains(&destroyed),
        "destroying an incomplete Depot never grants its Dropoff"
    );

    // Positive control: the observer does see a real completion grant, so the
    // assertion above cannot pass vacuously.
    let completed = spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::Depot,
        GridPos::new(40, 50),
    );
    let completed_entity = world
        .resource::<BuildingIndex>()
        .entity(completed)
        .expect("authored Depot is indexed");
    assert!(
        world.resource::<GrantLog>().0.contains(&completed_entity),
        "the Dropoff observer sees a genuine completion grant"
    );
    assert!(
        world.get::<Dropoff>(surviving).is_none(),
        "the surviving incomplete Depot still has no Dropoff"
    );
}

/// A route failure detected inside movement is released only after the
/// movement snapshot writebacks: releasing inside the loop would let this
/// worker's own writeback remove the replacement `MoveOrder`. The just-failed
/// site is skipped, so an equally reachable alternate site wins even though
/// the failed site is nearer. Because the construction dispatch was
/// automatic, the failure stays out of player command feedback.
#[test]
fn failed_construction_route_releases_after_writeback_to_the_next_site() {
    let (mut world, mut map, builder) = setup_build_test();
    let active = place_test_wall(&mut world, &mut map, GridPos::new(12, 10));
    let next = place_test_wall(&mut world, &mut map, GridPos::new(24, 10));
    let slot = match world.get::<WorkerTask>(builder) {
        Some(WorkerTask::ToConstruction { building, slot, .. }) if *building == active => *slot,
        other => panic!("placement must task the builder, got {other:?}"),
    };
    map.set_blocked(slot, true);

    step_movement(&mut world, &map, SIM_STEP_SECONDS);

    let WorkerTask::ToConstruction {
        building,
        slot: new_slot,
        resume,
    } = world.get::<WorkerTask>(builder).unwrap().clone()
    else {
        panic!(
            "a failed construction route must be released, not idled: {:?}",
            world.get::<WorkerTask>(builder)
        );
    };
    assert_eq!(
        building, next,
        "the just-failed site is skipped on its own release"
    );
    assert_eq!(resume, None);
    let order = world
        .get::<MoveOrder>(builder)
        .expect("the replacement route must survive this worker's snapshot writeback");
    assert_eq!(order.goal, new_slot);
    assert!(
        world
            .get_resource::<LastRouteReject>()
            .and_then(|rejects| rejects.0.get(&TeamId(1)))
            .is_none(),
        "an automatically assigned construction route fails silently"
    );
}

/// A failed construction handoff is released only after *every* movement
/// writeback, including a non-failing mover that started on the alternate
/// site's only approach cell and leaves it this step. Seeding reservations
/// from the pre-step positions would keep that cell claimed and leave the
/// builder without the slot.
#[test]
fn failed_construction_release_sees_a_later_movers_writeback() {
    let (mut world, mut map, builder) = setup_build_test();
    let active = place_test_wall(&mut world, &mut map, GridPos::new(12, 10));
    let alternate = place_test_wall(&mut world, &mut map, GridPos::new(24, 10));
    let slot = leave_one_approach_cell(&mut map, GridPos::new(24, 10));

    // A non-failing mover starts on the alternate site's only approach cell
    // and walks three cells north in this one step; its goal is nowhere near
    // the slot, so only its old position could block the handoff.
    let mover = spawn_test_worker(&mut world, 5, map.cell_center(slot), WorkerTask::Idle);
    let destination = GridPos::new(slot.x, slot.y - 3);
    world.entity_mut(mover).insert(MoveOrder {
        waypoints: vec![map.cell_center(destination)],
        next: 0,
        goal: destination,
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });

    let active_slot = match world.get::<WorkerTask>(builder) {
        Some(WorkerTask::ToConstruction { building, slot, .. }) if *building == active => *slot,
        other => panic!("placement must task the builder, got {other:?}"),
    };
    map.set_blocked(active_slot, true);

    step_movement(&mut world, &map, 1.0);

    assert_ne!(
        map.world_to_cell(world.get::<SimPosition>(mover).unwrap().current),
        slot,
        "premise: the mover vacates the shared cell in this step"
    );
    assert!(
        world.get::<MoveOrder>(mover).is_none(),
        "premise: the mover's route finished inside this step"
    );
    assert!(
        matches!(
            world.get::<WorkerTask>(builder),
            Some(WorkerTask::ToConstruction { building, slot: assigned, .. })
                if *building == alternate && *assigned == slot
        ),
        "the release must see the mover's final writeback and take the vacated slot: {:?}",
        world.get::<WorkerTask>(builder)
    );
    let order = world
        .get::<MoveOrder>(builder)
        .expect("the replacement route is installed");
    assert_eq!(order.goal, slot);
}

/// Multiple construction routes may fail in one movement tick. Captured after
/// every writeback, they release in stable `UnitId` order across ECS insertion
/// order: the lower id takes the one alternate slot, the next returns to its
/// source, the last idles.
#[test]
fn failed_construction_routes_release_in_unit_id_order() {
    let (mut world, mut map, _idle) = setup_build_test();
    spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(50),
        BuildingKind::Wall,
        GridPos::new(20, 20),
    );
    spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(52),
        BuildingKind::Wall,
        GridPos::new(40, 20),
    );
    let only_slot = leave_one_approach_cell(&mut map, GridPos::new(40, 20));
    spawn_test_source(
        &mut world,
        &mut map,
        ResourceId(1),
        ResourceKind::Food,
        GridPos::new(50, 40),
        40,
    );
    let source_slot = leave_one_approach_cell(&mut map, GridPos::new(50, 40));
    let blocked_goals = [
        GridPos::new(19, 20),
        GridPos::new(21, 20),
        GridPos::new(20, 21),
    ];

    // Worker 9 is inserted first but must lose to the lower ids; all three
    // are walking to blocked goals of the same site.
    for (index, (id, resume)) in [(9u32, Some(ResourceId(1))), (2, None), (3, None)]
        .into_iter()
        .enumerate()
    {
        let goal = blocked_goals[index];
        let worker = spawn_test_worker(
            &mut world,
            id,
            Vec2::new(18.5 + index as f32, 24.5),
            WorkerTask::ToConstruction {
                building: BuildingId(50),
                slot: goal,
                resume,
            },
        );
        world.entity_mut(worker).insert(MoveOrder {
            waypoints: vec![map.cell_center(goal)],
            next: 0,
            goal,
            map_revision: map.revision(),
            last_failed_replan: None,
            confine: None,
        });
    }
    for goal in blocked_goals {
        map.set_blocked(goal, true);
    }

    step_movement(&mut world, &map, SIM_STEP_SECONDS);

    let task = |id: u32| {
        world
            .resource::<UnitIndex>()
            .entity(UnitId(id))
            .and_then(|entity| world.get::<WorkerTask>(entity).cloned())
    };
    assert!(
        matches!(
            task(2),
            Some(WorkerTask::ToConstruction { building, slot, .. })
                if building == BuildingId(52) && slot == only_slot
        ),
        "the lowest released id takes the alternate slot: {:?}",
        task(2)
    );
    assert!(
        matches!(
            task(9),
            Some(WorkerTask::ToSource { source, slot })
                if source == ResourceId(1) && slot == source_slot
        ),
        "a released id with a remembered source returns to it: {:?}",
        task(9)
    );
    assert_eq!(
        task(3),
        Some(WorkerTask::Idle),
        "the remaining released id idles"
    );
    assert!(
        world
            .get::<MoveOrder>(world.resource::<UnitIndex>().entity(UnitId(2)).unwrap())
            .is_some(),
        "the replacement route survives the failing worker's writeback"
    );
}

/// The canonical tick forwards the wave clock's exact whole-second crossing to
/// construction: one attempt at the boundary, none in between, no repeated
/// per-tick retries.
#[test]
fn idle_sweep_retries_only_on_the_canonical_whole_second_crossing() {
    let (mut world, mut map, worker) = setup_build_test();
    spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(50),
        BuildingKind::Wall,
        GridPos::new(40, 40),
    );
    seal_worker_in(&world, &mut map, worker);

    let base = map.path_call_count();
    for _ in 0..19 {
        step_tick(&mut world, &mut map, SIM_STEP_SECONDS);
    }
    assert_eq!(
        map.path_call_count(),
        base,
        "no sweep attempt between whole-second boundaries"
    );
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));

    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);
    let after_first = map.path_call_count();
    assert_eq!(
        after_first - base,
        2,
        "one fast-path miss and one flood at the first whole-second boundary"
    );
    assert_eq!(
        world.get::<WorkerTask>(worker),
        Some(&WorkerTask::Idle),
        "an unreachable site keeps waiting"
    );

    for _ in 0..19 {
        step_tick(&mut world, &mut map, SIM_STEP_SECONDS);
    }
    assert_eq!(
        map.path_call_count(),
        after_first,
        "no repeated attempt inside the next second"
    );
    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        map.path_call_count() - after_first,
        2,
        "the next boundary retries exactly once"
    );
}

/// A site sealed from an idle worker is staffed on the first whole-second
/// boundary after the path opens — less than one simulated second later, never
/// inside the gap.
#[test]
fn idle_sweep_assigns_within_one_simulated_second_of_a_path_opening() {
    let (mut world, mut map, worker) = setup_build_test();
    let site = spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(50),
        BuildingKind::Wall,
        GridPos::new(40, 40),
    );
    let sealed = seal_worker_in(&world, &mut map, worker);
    for _ in 0..20 {
        step_tick(&mut world, &mut map, SIM_STEP_SECONDS);
    }
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));

    for _ in 0..5 {
        step_tick(&mut world, &mut map, SIM_STEP_SECONDS);
    }
    for cell in sealed {
        map.set_blocked(cell, false);
    }
    for _ in 0..14 {
        step_tick(&mut world, &mut map, SIM_STEP_SECONDS);
    }
    assert_eq!(
        world.get::<WorkerTask>(worker),
        Some(&WorkerTask::Idle),
        "opening a path must not assign between whole-second boundaries"
    );

    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::ToConstruction { building, .. }) if *building == BuildingId(50)
        ),
        "the next boundary assigns the newly reachable site within one simulated second"
    );
    assert!(!world.get::<Building>(site).unwrap().construction.complete);
}

/// Full sites and sites with no free approach cell cost no A* search, and a
/// world with no understaffed site or no eligible idle worker never searches
/// at all.
#[test]
fn idle_sweep_makes_no_path_searches_for_full_or_unavailable_work() {
    let (mut world, mut map, worker) = setup_build_test();
    let full = spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(50),
        BuildingKind::Wall,
        GridPos::new(40, 40),
    );
    let full_slots = Footprint::new(GridPos::new(40, 40), 1, 1).perimeter_cells();
    let mut staffed = Vec::new();
    for (index, id) in [2u32, 3, 4, 5].into_iter().enumerate() {
        staffed.push(spawn_test_worker(
            &mut world,
            id,
            Vec2::new(10.5 + index as f32, 12.5),
            WorkerTask::ToConstruction {
                building: BuildingId(50),
                slot: full_slots[index],
                resume: None,
            },
        ));
    }
    let idle = spawn_test_worker(&mut world, 6, Vec2::new(20.5, 20.5), WorkerTask::Idle);
    let base = map.path_call_count();
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    assert_eq!(
        map.path_call_count(),
        base,
        "a full site must not trigger a path search"
    );
    assert_eq!(world.get::<WorkerTask>(idle), Some(&WorkerTask::Idle));

    // Understaffed but every approach cell is blocked.
    spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(51),
        BuildingKind::Wall,
        GridPos::new(30, 30),
    );
    for cell in Footprint::new(GridPos::new(30, 30), 1, 1).perimeter_cells() {
        map.set_blocked(cell, true);
    }
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    assert_eq!(
        map.path_call_count(),
        base,
        "an approach-slot test must run before A*"
    );
    assert_eq!(world.get::<WorkerTask>(idle), Some(&WorkerTask::Idle));

    // No understaffed site at all.
    world
        .get_mut::<Building>(full)
        .unwrap()
        .construction
        .complete = true;
    let blocked_site = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(51))
        .unwrap();
    world
        .get_mut::<Building>(blocked_site)
        .unwrap()
        .construction
        .complete = true;
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    assert_eq!(map.path_call_count(), base);

    // No eligible idle worker.
    let unavailable = spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(52),
        BuildingKind::Wall,
        GridPos::new(24, 40),
    );
    world.entity_mut(worker).insert(WorkerTask::Gathering {
        source: ResourceId(9),
    });
    // The idle worker 6 is still eligible, so park it on a non-idle task too.
    world.entity_mut(idle).insert(WorkerTask::Gathering {
        source: ResourceId(9),
    });
    // Completing the Wall released its en-route builders to Idle; park them
    // as well so the sweep has no eligible worker at all.
    for entity in staffed {
        world.entity_mut(entity).insert(WorkerTask::Gathering {
            source: ResourceId(9),
        });
    }
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    assert_eq!(
        map.path_call_count(),
        base,
        "no idle worker means no path search"
    );
    assert!(
        !world
            .get::<Building>(unavailable)
            .unwrap()
            .construction
            .complete
    );
    assert_eq!(
        assigned_builders(&world, BuildingId(52)),
        Vec::<UnitId>::new()
    );
}

/// The isolated public step never sweeps; `step_worker_sweep` assigns the idle worker.
#[test]
fn isolated_step_construction_never_sweeps_and_the_tick_honours_sweep_due() {
    let (mut world, mut map, worker) = setup_build_test();
    spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(50),
        BuildingKind::Wall,
        GridPos::new(40, 40),
    );
    let base = map.path_call_count();
    for _ in 0..40 {
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
    }
    assert_eq!(
        world.get::<WorkerTask>(worker),
        Some(&WorkerTask::Idle),
        "the isolated public step is progression only"
    );
    assert_eq!(map.path_call_count(), base);

    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    assert!(
        matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::ToConstruction { building, .. }) if *building == BuildingId(50)
        ),
        "step_worker_sweep assigns the idle worker"
    );
}

/// Paused and settled Result freeze the sweep and lost-Gate rebuild; reset
/// despawns the site and workers, drops the wave clock and leaves nothing to
/// sweep.
#[test]
fn idle_sweep_is_frozen_outside_playing_and_after_reset() {
    let (mut world, mut map, worker) = setup_build_test();
    spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(50),
        BuildingKind::Wall,
        GridPos::new(40, 40),
    );
    let lost_cell = starting_wall_gates()[0];
    world.insert_resource(LostGates(vec![lost_cell]));
    world
        .resource_mut::<TeamEconomy>()
        .0
        .get_mut(&TeamId(1))
        .unwrap()
        .stockpile
        .scrap = 100;
    for phase in [
        MatchPhase::Paused,
        MatchPhase::Result(crate::session::MatchResult(TeamId(2))),
    ] {
        world.insert_resource(MatchSession { phase });
        let base = map.path_call_count();
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
        step_worker_sweep(&mut world, &mut map);
        assert_eq!(
            map.path_call_count(),
            base,
            "{phase:?} must freeze the sweep"
        );
        assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
        assert_eq!(
            world.resource::<LostGates>().0,
            vec![lost_cell],
            "{phase:?} must freeze lost-Gate rebuilds"
        );
        assert_eq!(
            world.resource::<TeamEconomy>().0[&TeamId(1)]
                .stockpile
                .scrap,
            100
        );
    }

    world.remove_resource::<LostGates>();
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    assert!(
        matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::ToConstruction { .. })
        ),
        "Playing releases the freeze"
    );

    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(world.get_resource::<WaveState>().is_some());
    clear_match_world(&mut world);
    assert!(world.get_resource::<UnitIndex>().is_none());
    assert!(world.get_resource::<BuildingIndex>().is_none());
    assert!(
        world.get_resource::<WaveState>().is_none(),
        "reset drops the wave clock that owns the sweep cadence"
    );
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
}

/// A site's freed slot is backfilled by another idle worker: after a builder
/// is killed, and after another is explicitly transferred away.
#[test]
fn idle_sweep_backfills_a_slot_freed_by_a_dead_or_transferred_builder() {
    let (mut world, mut map, builder) = setup_build_test();
    spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(50),
        BuildingKind::Wall,
        GridPos::new(40, 40),
    );
    let slots = Footprint::new(GridPos::new(40, 40), 1, 1).perimeter_cells();
    world
        .entity_mut(builder)
        .insert(WorkerTask::ToConstruction {
            building: BuildingId(50),
            slot: slots[0],
            resume: None,
        });
    for (index, id) in [2u32, 3, 4].into_iter().enumerate() {
        spawn_test_worker(
            &mut world,
            id,
            Vec2::new(10.5 + index as f32, 12.5),
            WorkerTask::ToConstruction {
                building: BuildingId(50),
                slot: slots[index + 1],
                resume: None,
            },
        );
    }
    spawn_test_worker(&mut world, 5, Vec2::new(20.5, 20.5), WorkerTask::Idle);
    assert_eq!(assigned_builders(&world, BuildingId(50)).len(), 4);

    destroy_unit(&mut world, builder);
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    assert_eq!(
        assigned_builders(&world, BuildingId(50)),
        vec![UnitId(2), UnitId(3), UnitId(4), UnitId(5)],
        "the killed builder's slot is backfilled at the next sweep"
    );

    // An explicit transfer leaves another slot open even before the mover
    // arrives anywhere.
    spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(51),
        BuildingKind::Wall,
        GridPos::new(50, 30),
    );
    let transfer = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(2)],
            building: BuildingId(51),
        },
    );
    assert_eq!(transfer.reject, None, "transfer rejected: {transfer:?}");
    assert_eq!(
        world.get::<WorkerTask>(world.resource::<UnitIndex>().entity(UnitId(2)).unwrap()),
        Some(&WorkerTask::ToConstruction {
            building: BuildingId(51),
            slot: Footprint::new(GridPos::new(50, 30), 1, 1).perimeter_cells()[0],
            resume: None,
        })
    );
    spawn_test_worker(&mut world, 6, Vec2::new(22.5, 22.5), WorkerTask::Idle);
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    assert_eq!(
        assigned_builders(&world, BuildingId(50)),
        vec![UnitId(3), UnitId(4), UnitId(5), UnitId(6)],
        "a transferred builder's old slot is backfilled at the next sweep"
    );
}

/// Sites are visited in stable `BuildingId` order — the nearest site does not
/// jump the queue — and the nearest eligible idle worker wins.
#[test]
fn idle_sweep_orders_sites_by_id_and_workers_by_distance() {
    // Site order: the worker stands nearest the higher-id site, but the lower
    // id is visited first.
    let (mut world, mut map, _worker) = setup_build_test();
    spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(50),
        BuildingKind::Wall,
        GridPos::new(30, 10),
    );
    spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(51),
        BuildingKind::Wall,
        GridPos::new(14, 10),
    );
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    assert_eq!(assigned_builders(&world, BuildingId(50)), vec![UnitId(1)]);
    assert!(assigned_builders(&world, BuildingId(51)).is_empty());

    // Distance order on a fresh world: the farther lower-id worker loses to
    // the nearer higher-id worker for the site's single free slot.
    let (mut world, mut map, _far) = setup_build_test();
    spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(50),
        BuildingKind::Wall,
        GridPos::new(40, 40),
    );
    leave_one_approach_cell(&mut map, GridPos::new(40, 40));
    let near = spawn_test_worker(&mut world, 2, Vec2::new(38.5, 40.5), WorkerTask::Idle);
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    assert_eq!(
        assigned_builders(&world, BuildingId(50)),
        vec![UnitId(2)],
        "the nearest idle worker is assigned"
    );
    assert!(world.get::<MoveOrder>(near).is_some());
}

/// The sweep never steals a gatherer or a worker under an explicit move order
/// and performs no path search when no eligible worker exists.
#[test]
fn idle_sweep_never_steals_gatherers_or_explicit_moves() {
    let (mut world, mut map, worker) = setup_build_test();
    spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(50),
        BuildingKind::Wall,
        GridPos::new(40, 40),
    );
    world.entity_mut(worker).insert(WorkerTask::Gathering {
        source: ResourceId(7),
    });
    let mover = spawn_test_worker(&mut world, 2, Vec2::new(20.5, 20.5), WorkerTask::Idle);
    let goal = GridPos::new(24, 20);
    world.entity_mut(mover).insert(MoveOrder {
        waypoints: vec![map.cell_center(goal)],
        next: 0,
        goal,
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });

    let base = map.path_call_count();
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    assert_eq!(map.path_call_count(), base);
    assert_eq!(
        world.get::<WorkerTask>(worker),
        Some(&WorkerTask::Gathering {
            source: ResourceId(7)
        })
    );
    assert_eq!(world.get::<WorkerTask>(mover), Some(&WorkerTask::Idle));
    assert_eq!(
        assigned_builders(&world, BuildingId(50)),
        Vec::<UnitId>::new()
    );
}

/// A valid site sealed inside a walled pocket is a legal but unreachable
/// destination: the idle sweep must not run one failed A* per approach cell on
/// every whole second. One component flood answers every approach cell for the
/// first worker, every later worker in the same component answers from the
/// batch memo with no search at all, and the pocket's opening is staffed on the
/// next boundary.
#[test]
fn idle_sweep_sealed_site_costs_one_component_search_and_staffs_when_it_opens() {
    let (mut world, mut map, _worker) = setup_build_test();
    let anchor = GridPos::new(30, 30);
    let footprint = Footprint::new(anchor, 2, 2);
    spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(50),
        BuildingKind::Bunkhouse,
        anchor,
    );
    // Block the ring two cells out from the footprint. The site's twelve
    // approach cells stay walkable but sealed away from the four workers.
    let mut sealed = Vec::new();
    for y in anchor.y - 2..=anchor.y + 3 {
        for x in anchor.x - 2..=anchor.x + 3 {
            if x > anchor.x - 2 && x < anchor.x + 3 && y > anchor.y - 2 && y < anchor.y + 3 {
                continue;
            }
            let cell = GridPos::new(x, y);
            map.set_blocked(cell, true);
            sealed.push(cell);
        }
    }
    for id in [2u32, 3, 4] {
        spawn_test_worker(
            &mut world,
            id,
            Vec2::new(5.5 + id as f32, 47.5),
            WorkerTask::Idle,
        );
    }
    assert_eq!(
        footprint
            .perimeter_cells()
            .iter()
            .filter(|cell| map.is_walkable(**cell))
            .count(),
        12,
        "the pocket holds the full twelve-cell approach ring"
    );

    let base = map.path_call_count();
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    let first_sweep = map.path_call_count() - base;
    assert_eq!(
        first_sweep, 2,
        "one fast-path miss plus one component flood for the whole sweep, \
         not one search per approach cell"
    );
    assert_eq!(
        assigned_builders(&world, BuildingId(50)),
        Vec::<UnitId>::new(),
        "an unreachable site keeps waiting"
    );

    for _ in 0..19 {
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
    }
    assert_eq!(
        map.path_call_count(),
        base + first_sweep,
        "no search between whole-second boundaries"
    );
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    let second_sweep = map.path_call_count() - base - first_sweep;
    assert_eq!(
        second_sweep, 2,
        "a repeated sweep stays bounded, not one search per approach cell"
    );

    for cell in sealed {
        map.set_blocked(cell, false);
    }
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    assert_eq!(
        assigned_builders(&world, BuildingId(50)),
        vec![UnitId(1), UnitId(2), UnitId(3), UnitId(4)],
        "opening the pocket staffs the waiting site on the next boundary"
    );
}

/// A site with one legal but isolated approach cell must bound work across the
/// idle workers of a batch: the single fast-path miss is followed by one
/// exhaustive flood that memoizes the component, so the other workers answer
/// without a search. Opening the slot staffs on the next boundary.
#[test]
fn idle_sweep_one_slot_sealed_site_bounds_searches_and_staffs_when_it_opens() {
    let (mut world, mut map, _worker) = setup_build_test();
    let anchor = GridPos::new(30, 30);
    spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(50),
        BuildingKind::Wall,
        anchor,
    );
    // Keep only the one approach cell (31,30) walkable, then isolate it from
    // the outside at (32,30). Its other neighbours are the blocked footprint
    // and blocked perimeter cells.
    for y in anchor.y - 1..=anchor.y + 1 {
        for x in anchor.x - 1..=anchor.x + 1 {
            if (x == anchor.x && y == anchor.y) || (x == 31 && y == 30) {
                continue;
            }
            map.set_blocked(GridPos::new(x, y), true);
        }
    }
    let gate_cell = GridPos::new(32, 30);
    map.set_blocked(gate_cell, true);
    for (id, y) in [2u32, 3, 4].into_iter().zip([42.5, 43.5, 44.5]) {
        spawn_test_worker(&mut world, id, Vec2::new(10.5, y), WorkerTask::Idle);
    }
    assert_eq!(
        Footprint::new(anchor, 1, 1)
            .perimeter_cells()
            .iter()
            .filter(|cell| map.is_walkable(**cell))
            .count(),
        1,
        "exactly one legal approach cell"
    );
    assert!(map.is_walkable(GridPos::new(31, 30)));

    let base = map.path_call_count();
    let nodes_base = map.path_node_count();
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    assert_eq!(
        map.path_call_count() - base,
        2,
        "one fast-path miss plus one exhaustive flood for the whole sweep"
    );
    let nodes = map.path_node_count() - nodes_base;
    assert!(
        nodes < 10_000,
        "four workers must not each traverse the component: {nodes} nodes"
    );
    assert_eq!(
        assigned_builders(&world, BuildingId(50)),
        Vec::<UnitId>::new(),
        "an unreachable site keeps waiting"
    );

    for _ in 0..19 {
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
    }
    assert_eq!(
        map.path_call_count(),
        base + 2,
        "no search between whole-second boundaries"
    );
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    assert_eq!(
        map.path_call_count() - base,
        4,
        "the next boundary retries with the same bounded two searches"
    );

    map.set_blocked(gate_cell, false);
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);
    assert_eq!(
        assigned_builders(&world, BuildingId(50)).len(),
        1,
        "opening the single slot staffs one worker on the next boundary"
    );
    assert!(map.is_walkable(GridPos::new(31, 30)));
}

/// A reachable first-ranked approach cell keeps the plain A* fast path: an
/// isolated lower-ranked perimeter corner must not make each worker exhaust the
/// component before returning its successful assignment. The node count proves
/// the isolated corner is never explored.
#[test]
fn staffing_keeps_the_first_reachable_slot_fast_when_a_later_slot_is_isolated() {
    let (mut world, mut map, _worker) = setup_build_test();
    let anchor = GridPos::new(13, 10);
    let footprint = Footprint::new(anchor, 2, 2);
    for (id, y) in [2u32, 3, 4].into_iter().zip([11.5, 12.5, 13.5]) {
        spawn_test_worker(&mut world, id, Vec2::new(10.5, y), WorkerTask::Idle);
    }
    // The last-ranked walkable approach cell is (15,12). Isolate it while the
    // first-ranked (12,9) and the other reachable slots stay open.
    let isolated = GridPos::new(15, 12);
    for (x, y) in [(14, 12), (16, 12), (15, 11), (15, 13)] {
        map.set_blocked(GridPos::new(x, y), true);
    }
    assert!(map.is_walkable(isolated));
    assert_eq!(
        footprint.perimeter_cells().first().copied(),
        Some(GridPos::new(12, 9)),
        "the first-ranked candidate stays reachable"
    );
    assert_eq!(
        footprint.perimeter_cells().last().copied(),
        Some(isolated),
        "the isolated corner is the last-ranked candidate"
    );

    let calls_before = map.path_call_count();
    let nodes_before = map.path_node_count();
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Bunkhouse,
            anchor,
        },
    );
    assert_eq!(result.reject, None, "placement rejected: {result:?}");
    assert_eq!(
        assigned_builders(&world, BuildingId(10)),
        vec![UnitId(1), UnitId(2), UnitId(3), UnitId(4)],
        "all four workers take reachable slots"
    );
    assert_eq!(
        map.path_call_count() - calls_before,
        4,
        "one focused route search per worker"
    );
    let nodes = map.path_node_count() - nodes_before;
    assert!(
        nodes < 1000,
        "the isolated corner must not force a component traversal: {nodes} nodes"
    );
}

/// An exhausted fallback flood is memoized even when a later-ranked candidate
/// is usable: the next worker in that component skips the candidates outside it
/// and takes the fast path to a reachable one instead of flooding again.
#[test]
fn slot_picker_memoizes_an_exhausted_component_with_a_usable_later_candidate() {
    let mut map = GridMap::new(16, 16);
    // A sealed three-cell pocket keeps (10,10) and (11,10) walkable but
    // unreachable; (3,3) is reachable from the start.
    for y in 9..=11 {
        for x in 9..=13 {
            if x > 9 && x < 13 && y == 10 {
                continue;
            }
            map.set_blocked(GridPos::new(x, y), true);
        }
    }
    let candidates = [
        GridPos::new(10, 10),
        GridPos::new(11, 10),
        GridPos::new(3, 3),
    ];
    assert!(candidates.iter().all(|cell| map.is_walkable(*cell)));
    let mut memo = ReachabilityCache::default();

    let calls_before = map.path_call_count();
    let first =
        pick_reachable_slot_memoized(&map, TeamId(1), GridPos::new(1, 1), &candidates, &mut memo);
    assert_eq!(
        first.map(|(slot, _)| slot),
        Ok(GridPos::new(3, 3)),
        "the first reachable candidate in rank order wins"
    );
    assert_eq!(
        map.path_call_count() - calls_before,
        2,
        "one fast-path miss and one exhaustive fallback flood"
    );

    let calls_before = map.path_call_count();
    let nodes_before = map.path_node_count();
    let second =
        pick_reachable_slot_memoized(&map, TeamId(1), GridPos::new(4, 4), &candidates, &mut memo);
    assert_eq!(
        second.map(|(slot, _)| slot),
        Ok(GridPos::new(3, 3)),
        "the memoized component keeps the ranked reachable candidate"
    );
    assert_eq!(
        map.path_call_count() - calls_before,
        1,
        "the memoized worker takes the single fast path, not another flood"
    );
    assert!(
        map.path_node_count() - nodes_before < 100,
        "the memo hit routes directly to the usable candidate"
    );
}

/// A hidden enemy unit can sit in a pocket deeper than the old seven-ring
/// displacement cap. The whole-map landing search pushes it outside the sealed
/// pocket before the footprint blocks, so the accepted site never leaves it on
/// an unwalkable start cell.
#[test]
fn hidden_unit_in_a_sealed_pocket_is_displaced_past_the_old_ring_cap() {
    let (mut world, mut map, worker) = setup_build_test();
    let anchor = GridPos::new(13, 10);
    let footprint = Footprint::new(anchor, 1, 1);
    reveal(&mut world, &map);
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(55.5, 55.5)));
    refresh_visibility(&mut world, &map);
    assert!(
        explored_by(&world, TeamId(1), anchor) && !visible_to(&world, TeamId(1), anchor),
        "the pocket is explored fog, not current vision"
    );

    let enemy = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        map.cell_center(anchor),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    // The one unblocked approach cell is itself a hidden enemy Wall: the
    // preview rightly treats it as potential, and every real approach cell
    // around the site is blocked.
    spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(2),
        BuildingKind::Wall,
        GridPos::new(14, 10),
    );
    for dy in -7..=7 {
        for dx in -7..=7 {
            if dx == 0 && dy == 0 {
                continue;
            }
            map.set_blocked(GridPos::new(anchor.x + dx, anchor.y + dy), true);
        }
    }
    assert_eq!(
        footprint
            .perimeter_cells()
            .iter()
            .filter(|cell| map.is_walkable(**cell))
            .count(),
        0,
        "no real approach cell survives"
    );
    assert!(
        !visible_to(&world, TeamId(1), GridPos::new(14, 10)),
        "the blocking Wall is hidden"
    );
    assert!(
        validate_placement(&world, &map, TeamId(1), BuildingKind::Wall, anchor).is_ok(),
        "a hidden potential approach keeps the preview valid"
    );

    let scrap_before = world.resource::<TeamEconomy>().0[&TeamId(1)]
        .stockpile
        .scrap;
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Wall,
            anchor,
        },
    );
    assert_eq!(result.reject, None, "placement rejected: {result:?}");
    assert_eq!(
        scrap_before
            - world.resource::<TeamEconomy>().0[&TeamId(1)]
                .stockpile
                .scrap,
        building_spec(BuildingKind::Wall).cost.scrap,
        "the accepted site is paid once"
    );
    let cell = map.world_to_cell(world.get::<SimPosition>(enemy).unwrap().current);
    assert!(
        !footprint.cells().contains(&cell) && map.is_walkable(cell),
        "the hidden unit was pushed outside the sealed pocket: {cell:?}"
    );
    assert!(
        map.find_path(TeamId(2), cell, GridPos::new(50, 50))
            .is_some(),
        "the displaced unit is not entombed: the route planner can leave {cell:?}"
    );
}

/// When even a whole-map landing search finds no open cell, the authoritative
/// commit rejects before spending. Nothing is charged, the map is untouched,
/// and a hidden unit keeps its walkable cell instead of being sealed under the
/// new footprint.
#[test]
fn placement_rejects_before_spending_when_a_hidden_occupant_has_nowhere_to_land() {
    let (mut world, mut map, worker) = setup_build_test();
    let anchor = GridPos::new(13, 10);
    reveal(&mut world, &map);
    world
        .entity_mut(worker)
        .insert(SimPosition::new(Vec2::new(55.5, 55.5)));
    refresh_visibility(&mut world, &map);

    let enemy = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        map.cell_center(anchor),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(2),
        BuildingKind::Wall,
        GridPos::new(14, 10),
    );
    // Only the hidden unit's own cell is open ground; the hidden Wall keeps
    // the preview's approach floor satisfied without revealing anything.
    map.set_blocked_rect(
        GridPos::new(0, 0),
        GridPos::new(map.width() - 1, map.height() - 1),
    );
    map.set_blocked(anchor, false);
    assert!(
        footprint_landings(&world, &map, Footprint::new(anchor, 1, 1)).is_none(),
        "the commit preflight sees the occupant and finds no landing"
    );

    let stockpile_before = world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile;
    let revision_before = map.revision();
    let buildings_before = world.resource::<BuildingIndex>().iter().count();
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Wall,
            anchor,
        },
    );
    assert_eq!(
        result.reject,
        Some(RejectReason::Occupied),
        "no legal landing rejects as occupied"
    );
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile,
        stockpile_before,
        "the rejected placement spends nothing"
    );
    assert_eq!(map.revision(), revision_before, "the map is untouched");
    assert_eq!(
        world.resource::<BuildingIndex>().iter().count(),
        buildings_before,
        "no site was spawned"
    );
    assert_eq!(
        map.world_to_cell(world.get::<SimPosition>(enemy).unwrap().current),
        anchor,
        "the hidden unit keeps its cell"
    );
    assert!(map.is_walkable(anchor), "the unit's cell was never blocked");
}

// ---- Automatic repair ----------------------------------------------------

/// A bare battlefield grid plus a Team-1 economy holding `scrap` — the
/// focused repair fixture.
fn repair_test_world(scrap: u32) -> (World, GridMap) {
    let mut world = World::new();
    let mut economy = TeamEconomy::default();
    economy.insert_team(
        TeamId(1),
        ResourceStockpile {
            scrap,
            ..ResourceStockpile::default()
        },
    );
    world.insert_resource(economy);
    world.insert_resource(IdAllocator::new(1, 1, 1));
    (world, MapFixture::battlefield().map)
}

fn survival_ring_world() -> (World, GridMap) {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_survival(&mut world, &mut map, &fixture);
    (world, map)
}

/// A walkable 1×1 cell well inside the city interior whose whole perimeter
/// is walkable interior ground.
fn open_interior_site(map: &GridMap) -> GridPos {
    let interior = starting_wall_interior();
    for y in (interior.anchor.y + 10)..(interior.anchor.y + i32::from(interior.height) - 10) {
        for x in (interior.anchor.x + 10)..(interior.anchor.x + i32::from(interior.width) - 10) {
            let cell = GridPos::new(x, y);
            let perimeter = Footprint::new(cell, 1, 1).perimeter_cells();
            if map.is_walkable(cell)
                && perimeter
                    .iter()
                    .all(|candidate| map.is_walkable(*candidate) && interior.contains(*candidate))
            {
                return cell;
            }
        }
    }
    panic!("no open interior site");
}

fn spawn_damaged_completed(
    world: &mut World,
    map: &mut GridMap,
    kind: BuildingKind,
    anchor: GridPos,
    current: u32,
) -> (BuildingId, Entity) {
    let id = spawn_completed_building(world, map, TeamId(1), kind, anchor);
    let entity = world
        .resource::<BuildingIndex>()
        .entity(id)
        .expect("completed building indexed");
    world.get_mut::<Health>(entity).unwrap().current = current;
    (id, entity)
}

fn building_at_cell(world: &World, cell: GridPos) -> (BuildingId, Entity) {
    let index = world.resource::<BuildingIndex>();
    for (id, entity) in index.iter() {
        if world
            .get::<Footprint>(*entity)
            .is_some_and(|footprint| footprint.anchor == cell)
        {
            return (*id, *entity);
        }
    }
    panic!("no building at {cell:?}");
}

fn damage_building(world: &mut World, entity: Entity, current: u32) {
    world
        .get_mut::<Health>(entity)
        .expect("building health")
        .current = current;
}

fn assert_repair_stays_inside(world: &World, map: &GridMap, site: BuildingId, interior: Footprint) {
    for (_, entity) in world.resource::<UnitIndex>().iter() {
        let cell = map.world_to_cell(
            world
                .get::<SimPosition>(*entity)
                .expect("indexed unit position")
                .current,
        );
        assert!(
            interior.contains(cell),
            "Team-1 worker cell {cell:?} left the city interior"
        );
        let assigned = matches!(
            world.get::<WorkerTask>(*entity),
            Some(
                WorkerTask::ToConstruction { building, .. }
                    | WorkerTask::Constructing { building, .. }
            ) if *building == site
        );
        if assigned && let Some(order) = world.get::<MoveOrder>(*entity) {
            assert_eq!(
                order.confine,
                Some(interior),
                "repair MoveOrder must carry the city-interior confine"
            );
        }
    }
}

/// Drives one staffed repair to full health, asserting every tick that every
/// builder's actual cell stays inside the interior. Returns `(walked,
/// arrived)`.
fn drive_confined_repair(
    world: &mut World,
    map: &GridMap,
    site: BuildingId,
    interior: Footprint,
) -> (bool, bool) {
    let mut walking = false;
    let mut arrived = false;
    for _ in 0..1500 {
        step_movement(world, map, SIM_STEP_SECONDS);
        step_construction(world, map, SIM_STEP_SECONDS);
        assert_repair_stays_inside(world, map, site, interior);
        for id in assigned_builders(world, site) {
            let entity = world.resource::<UnitIndex>().entity(id).unwrap();
            match world.get::<WorkerTask>(entity) {
                Some(WorkerTask::ToConstruction { .. }) => walking = true,
                Some(WorkerTask::Constructing { .. }) => arrived = true,
                _ => {}
            }
        }
        let entity = world.resource::<BuildingIndex>().entity(site).unwrap();
        let health = *world.get::<Health>(entity).unwrap();
        if health.current == health.max && assigned_builders(world, site).is_empty() {
            return (walking, arrived);
        }
    }
    panic!("confined repair of {site:?} did not finish in 1500 ticks");
}

fn run_ring_repair_case(site_cell: GridPos) {
    let (mut world, mut map) = survival_ring_world();
    let idle_workers = world
        .resource::<UnitIndex>()
        .iter()
        .filter(|(_, entity)| world.get::<WorkerTask>(**entity) == Some(&WorkerTask::Idle))
        .count();
    assert_eq!(idle_workers, 4, "four builders are available");
    let (site, entity) = building_at_cell(&world, site_cell);
    let max = world.get::<Health>(entity).unwrap().max;
    damage_building(&mut world, entity, max - 20);
    let interior = starting_wall_interior();
    step_construction(&mut world, &map, 0.0);
    step_worker_sweep(&mut world, &mut map);
    assert!(
        !assigned_builders(&world, site).is_empty(),
        "repair site {site:?} at {site_cell:?} was not staffed"
    );
    let (walked, arrived) = drive_confined_repair(&mut world, &map, site, interior);
    assert!(walked, "no builder walked to {site:?}");
    assert!(arrived, "no builder arrived at {site:?}");
    let entity = world.resource::<BuildingIndex>().entity(site).unwrap();
    let health = *world.get::<Health>(entity).unwrap();
    assert_eq!(
        health.current, max,
        "repair site {site:?} did not heal fully"
    );
}

#[test]
fn north_gate_and_west_gate_repair_builders_stay_inside_the_city_interior() {
    let gates = starting_wall_gates();
    run_ring_repair_case(gates[0]); // North Gate
    run_ring_repair_case(gates[2]); // West Gate
}

#[test]
fn ring_corner_repair_builders_stay_inside_the_city_interior() {
    let interior = starting_wall_interior();
    let corner = GridPos::new(interior.anchor.x - 1, interior.anchor.y - 1);
    run_ring_repair_case(corner);
}

#[test]
fn breach_adjacent_wall_repair_builders_stay_inside_the_city_interior() {
    let (mut world, mut map) = survival_ring_world();
    let north_gate = starting_wall_gates()[0];
    let (_, gate_entity) = building_at_cell(&world, north_gate);
    destroy_building(&mut world, &mut map, gate_entity);
    assert!(
        map.is_walkable(north_gate),
        "the destroyed Gate opens its breach cell"
    );
    let wall_cell = GridPos::new(north_gate.x + 1, north_gate.y);
    let (wall, wall_entity) = building_at_cell(&world, wall_cell);
    assert_eq!(
        world.get::<Building>(wall_entity).unwrap().kind,
        BuildingKind::Wall
    );
    let max = world.get::<Health>(wall_entity).unwrap().max;
    damage_building(&mut world, wall_entity, max - 20);
    let interior = starting_wall_interior();
    step_construction(&mut world, &map, 0.0);
    step_worker_sweep(&mut world, &mut map);
    assert!(
        !assigned_builders(&world, wall).is_empty(),
        "the wall beside the breach was not staffed"
    );
    let (walked, arrived) = drive_confined_repair(&mut world, &map, wall, interior);
    assert!(
        walked && arrived,
        "the breach-adjacent wall repair did not run"
    );
    let health = *world.get::<Health>(wall_entity).unwrap();
    assert_eq!(health.current, max);
}

#[test]
fn repair_replan_mid_walk_stays_inside_the_city_interior() {
    let (mut world, mut map) = survival_ring_world();
    let gate_cell = starting_wall_gates()[0];
    let (site, site_entity) = building_at_cell(&world, gate_cell);
    let max = world.get::<Health>(site_entity).unwrap().max;
    damage_building(&mut world, site_entity, max - 40);
    let interior = starting_wall_interior();
    step_construction(&mut world, &map, 0.0);
    step_worker_sweep(&mut world, &mut map);
    assert!(!assigned_builders(&world, site).is_empty());

    for _ in 0..10 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
        assert_repair_stays_inside(&world, &map, site, interior);
    }

    let occupied: HashSet<GridPos> = world
        .resource::<UnitIndex>()
        .iter()
        .flat_map(|(_, entity)| {
            let mut cells = Vec::new();
            if let Some(position) = world.get::<SimPosition>(*entity) {
                cells.push(map.world_to_cell(position.current));
            }
            if let Some(order) = world.get::<MoveOrder>(*entity) {
                cells.push(order.goal);
            }
            cells
        })
        .collect();
    let mut blocker = None;
    'outer: for (_, entity) in world.resource::<UnitIndex>().iter() {
        let Some(WorkerTask::ToConstruction { building, .. }) = world.get::<WorkerTask>(*entity)
        else {
            continue;
        };
        if *building != site {
            continue;
        }
        let Some(order) = world.get::<MoveOrder>(*entity) else {
            continue;
        };
        for waypoint in order.waypoints.iter().skip(order.next + 2) {
            let cell = map.world_to_cell(*waypoint);
            if cell != order.goal
                && !occupied.contains(&cell)
                && map.is_walkable(cell)
                && interior.contains(cell)
            {
                blocker = Some(cell);
                break 'outer;
            }
        }
    }
    let blocker = blocker.expect("a builder route cell ahead of the walkers");
    let placed = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Wall,
            anchor: blocker,
        },
    );
    assert_eq!(
        placed.reject, None,
        "the blocking Wall placement was rejected: {placed:?}"
    );
    let revision = map.revision();
    let mut replanned = false;
    for _ in 0..1500 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
        assert_repair_stays_inside(&world, &map, site, interior);
        for id in assigned_builders(&world, site) {
            let entity = world.resource::<UnitIndex>().entity(id).unwrap();
            if let Some(order) = world.get::<MoveOrder>(entity) {
                assert_eq!(order.confine, Some(interior));
                if order.map_revision == revision {
                    assert!(
                        !order
                            .waypoints
                            .iter()
                            .any(|point| map.world_to_cell(*point) == blocker),
                        "the replanned route still crosses the new Wall"
                    );
                    replanned = true;
                }
            }
        }
        let health = *world.get::<Health>(site_entity).unwrap();
        if health.current == health.max && assigned_builders(&world, site).is_empty() {
            break;
        }
    }
    assert!(replanned, "no repair order replanned on the map revision");
    let health = *world.get::<Health>(site_entity).unwrap();
    assert_eq!(health.current, health.max);
}

#[test]
fn repair_site_with_no_free_interior_slot_is_skipped_and_worker_keeps_task() {
    let (mut world, mut map) = survival_ring_world();
    let interior = starting_wall_interior();
    let corner = GridPos::new(interior.anchor.x - 1, interior.anchor.y - 1);
    let (site, entity) = building_at_cell(&world, corner);
    let max = world.get::<Health>(entity).unwrap().max;
    damage_building(&mut world, entity, max - 20);
    let only_interior_slot = interior.anchor;
    assert!(
        Footprint::new(corner, 1, 1)
            .perimeter_cells()
            .contains(&only_interior_slot),
        "the corner's only interior perimeter cell is the interior anchor"
    );
    spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::Wall,
        only_interior_slot,
    );
    let worker = world
        .resource::<UnitIndex>()
        .entity(UnitId(1))
        .expect("seeded worker");
    let source = MapFixture::safe_source_ids(TeamId(1))[0];
    world
        .entity_mut(worker)
        .insert(WorkerTask::Gathering { source });
    let health_before = world.get::<Health>(entity).unwrap().current;

    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    step_worker_sweep(&mut world, &mut map);

    assert!(
        assigned_builders(&world, site).is_empty(),
        "no builder may be assigned when every interior slot is occupied"
    );
    assert_eq!(
        world.get::<WorkerTask>(worker),
        Some(&WorkerTask::Gathering { source }),
        "the gatherer keeps its old task when the repair site has no slot"
    );
    assert_eq!(world.get::<Health>(entity).unwrap().current, health_before);
    for id in [UnitId(2), UnitId(3), UnitId(4)] {
        let entity = world.resource::<UnitIndex>().entity(id).unwrap();
        assert_eq!(world.get::<WorkerTask>(entity), Some(&WorkerTask::Idle));
    }
}

#[test]
fn repair_candidates_must_stand_inside_the_city_interior() {
    let (mut world, mut map) = survival_ring_world();
    let interior = starting_wall_interior();
    let gate_cell = starting_wall_gates()[0];
    let (gate, entity) = building_at_cell(&world, gate_cell);
    let max = world.get::<Health>(entity).unwrap().max;
    damage_building(&mut world, entity, max - 20);

    // Put the nearest worker outside the ring, right beside the Gate.
    let outsider = world
        .resource::<UnitIndex>()
        .entity(UnitId(1))
        .expect("seeded worker");
    let outside = GridPos::new(gate_cell.x, gate_cell.y - 1);
    assert!(!interior.contains(outside) && map.is_walkable(outside));
    world
        .entity_mut(outsider)
        .insert(SimPosition::new(map.cell_center(outside)));

    step_construction(&mut world, &map, 0.0);
    step_worker_sweep(&mut world, &mut map);

    assert_eq!(
        world.get::<WorkerTask>(outsider),
        Some(&WorkerTask::Idle),
        "a worker outside the interior is not a repair candidate"
    );
    assert!(world.get::<MoveOrder>(outsider).is_none());
    let builders = assigned_builders(&world, gate);
    assert!(!builders.is_empty());
    assert!(
        !builders.contains(&UnitId(1)),
        "the outside worker took a repair slot"
    );
}

#[test]
fn repair_staffing_takes_only_idle_workers_not_nearer_gatherers() {
    let (mut world, mut map) = repair_test_world(100);
    let site = open_interior_site(&map);
    let max = building_spec(BuildingKind::Wall).max_health;
    let (wall, _) =
        spawn_damaged_completed(&mut world, &mut map, BuildingKind::Wall, site, max - 20);
    let slot = leave_one_approach_cell(&mut map, site);
    assert!(starting_wall_interior().contains(slot));
    let near = GridPos::new(site.x, site.y - 5);
    let far = GridPos::new(site.x, site.y + 10);
    assert!(map.is_walkable(near) && map.is_walkable(far));
    let gatherer = spawn_test_worker(
        &mut world,
        1,
        map.cell_center(near),
        WorkerTask::Gathering {
            source: ResourceId(7),
        },
    );
    let idle = spawn_test_worker(&mut world, 2, map.cell_center(far), WorkerTask::Idle);

    step_construction(&mut world, &map, 0.0);
    step_worker_sweep(&mut world, &mut map);

    assert_eq!(
        assigned_builders(&world, wall),
        vec![UnitId(2)],
        "only the idle worker is a repair candidate"
    );
    assert_eq!(
        world.get::<WorkerTask>(gatherer),
        Some(&WorkerTask::Gathering {
            source: ResourceId(7)
        }),
        "the nearer gatherer stays on its source loop"
    );
    assert!(matches!(
        world.get::<WorkerTask>(idle),
        Some(WorkerTask::ToConstruction { building, .. }) if *building == wall
    ));
}

#[test]
fn full_health_repair_releases_en_route_builder_without_progress() {
    let (mut world, mut map) = repair_test_world(100);
    let site = open_interior_site(&map);
    let max = building_spec(BuildingKind::Wall).max_health;
    let (wall, wall_entity) =
        spawn_damaged_completed(&mut world, &mut map, BuildingKind::Wall, site, max);
    let slot = Footprint::new(site, 1, 1).perimeter_cells()[0];
    let worker_cell = GridPos::new(site.x, site.y + 5);
    let worker = spawn_test_worker(
        &mut world,
        1,
        map.cell_center(worker_cell),
        WorkerTask::ToConstruction {
            building: wall,
            slot,
            resume: None,
        },
    );
    assert!(world.get::<RepairProgress>(wall_entity).is_none());

    step_construction(&mut world, &map, SIM_STEP_SECONDS);

    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    assert!(
        assigned_builders(&world, wall).is_empty(),
        "a full-health repair site must release even without RepairProgress"
    );
}

#[test]
fn an_idle_repair_builder_heals_fully_and_returns_to_idle() {
    let (mut world, mut map) = repair_test_world(100);
    let site = open_interior_site(&map);
    let max = building_spec(BuildingKind::Gate).max_health;
    let (gate, gate_entity) =
        spawn_damaged_completed(&mut world, &mut map, BuildingKind::Gate, site, max - 20);
    let worker_cell = GridPos::new(site.x, site.y + 5);
    let interior = starting_wall_interior();
    assert!(interior.contains(worker_cell) && map.is_walkable(worker_cell));
    let worker = spawn_test_worker(
        &mut world,
        1,
        map.cell_center(worker_cell),
        WorkerTask::Idle,
    );

    step_construction(&mut world, &map, 0.0);
    step_worker_sweep(&mut world, &mut map);
    assert!(
        matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::ToConstruction {
                building,
                resume: None,
                ..
            }) if *building == gate
        ),
        "the idle worker must be staffed without a gathering source"
    );

    let mut returned = false;
    for _ in 0..600 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
        assert_repair_stays_inside(&world, &map, gate, interior);
        let health = *world.get::<Health>(gate_entity).unwrap();
        if health.current == health.max
            && world.get::<WorkerTask>(worker) == Some(&WorkerTask::Idle)
        {
            returned = true;
            break;
        }
    }
    assert!(
        returned,
        "the idle repair builder did not return to Idle at full health"
    );
    assert_eq!(
        world.get::<Health>(gate_entity).unwrap().current,
        max,
        "the Gate did not heal fully"
    );
}

#[test]
fn a_repair_site_takes_at_most_four_builders() {
    let (mut world, mut map) = repair_test_world(100);
    let site = open_interior_site(&map);
    let max = building_spec(BuildingKind::Gate).max_health;
    let (gate, _) =
        spawn_damaged_completed(&mut world, &mut map, BuildingKind::Gate, site, max - 100);
    let interior = starting_wall_interior();
    let mut workers = Vec::new();
    for (index, (dx, dy)) in [(0, -4), (0, -6), (4, 0), (6, 0), (0, 4), (0, 6)]
        .into_iter()
        .enumerate()
    {
        let cell = GridPos::new(site.x + dx, site.y + dy);
        assert!(interior.contains(cell) && map.is_walkable(cell));
        workers.push(spawn_test_worker(
            &mut world,
            index as u32 + 1,
            map.cell_center(cell),
            WorkerTask::Idle,
        ));
    }

    step_construction(&mut world, &map, 0.0);
    step_worker_sweep(&mut world, &mut map);

    assert_eq!(
        assigned_builders(&world, gate).len(),
        4,
        "a repair site takes at most four builders"
    );
    let idle = workers
        .iter()
        .filter(|worker| world.get::<WorkerTask>(**worker) == Some(&WorkerTask::Idle))
        .count();
    assert_eq!(idle, 2, "the extra workers stay unassigned");
}

#[test]
fn resume_construction_on_a_damaged_completed_wall_still_rejects_locked() {
    let (mut world, mut map) = repair_test_world(100);
    let site = open_interior_site(&map);
    let (wall, _) = spawn_damaged_completed(&mut world, &mut map, BuildingKind::Wall, site, 2_000);
    let worker = spawn_test_worker(
        &mut world,
        1,
        map.cell_center(GridPos::new(site.x, site.y + 3)),
        WorkerTask::Idle,
    );
    let result = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![UnitId(1)],
            building: wall,
        },
    );
    assert_eq!(result.reject, Some(RejectReason::Locked));
    assert!(result.accepted_units.is_empty());
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
}

fn gate_heal_probe(arrived: u32, walking: u32) -> (u32, u32, Option<f32>) {
    let (mut world, mut map) = repair_test_world(100);
    let site = open_interior_site(&map);
    let (gate, entity) =
        spawn_damaged_completed(&mut world, &mut map, BuildingKind::Gate, site, 50);
    let interior = starting_wall_interior();
    let mut next_id = 1;
    for _ in 0..arrived {
        let cell = GridPos::new(site.x - 4, site.y + 5);
        assert!(interior.contains(cell) && map.is_walkable(cell));
        spawn_test_worker(
            &mut world,
            next_id,
            map.cell_center(cell),
            WorkerTask::Constructing {
                building: gate,
                resume: None,
            },
        );
        next_id += 1;
    }
    for _ in 0..walking {
        let cell = GridPos::new(site.x, site.y + 6);
        assert!(interior.contains(cell) && map.is_walkable(cell));
        spawn_test_worker(
            &mut world,
            next_id,
            map.cell_center(cell),
            WorkerTask::ToConstruction {
                building: gate,
                slot: GridPos::new(site.x + 2, site.y + 2),
                resume: None,
            },
        );
        next_id += 1;
    }
    let scrap_before = world.resource::<TeamEconomy>().0[&TeamId(1)]
        .stockpile
        .scrap;
    let health_before = world.get::<Health>(entity).unwrap().current;
    step_construction(&mut world, &map, 4.0);
    let health_after = world.get::<Health>(entity).unwrap().current;
    let scrap_after = world.resource::<TeamEconomy>().0[&TeamId(1)]
        .stockpile
        .scrap;
    (
        health_after - health_before,
        scrap_before - scrap_after,
        world
            .get::<RepairProgress>(entity)
            .map(|progress| progress.0),
    )
}

#[test]
fn repair_heal_rate_scales_with_arrived_builders_up_to_four_and_walkers_add_nothing() {
    for arrived in 1..=4 {
        let (healed, spent, _) = gate_heal_probe(arrived, 0);
        assert_eq!(
            healed,
            arrived * 100,
            "{arrived} builders heal 25 HP/s each over 4 s"
        );
        assert_eq!(spent, arrived * 5);
    }
    let (healed, spent, _) = gate_heal_probe(5, 0);
    assert_eq!(healed, 400, "a fifth builder adds nothing past the cap");
    assert_eq!(spent, 20);

    let (healed, spent, progress) = gate_heal_probe(0, 4);
    assert_eq!(healed, 0, "walking builders add nothing");
    assert_eq!(spent, 0);
    assert_eq!(progress, None);
    let (healed_mixed, spent_mixed, _) = gate_heal_probe(2, 3);
    assert_eq!(
        healed_mixed, 200,
        "walkers beside arrived builders add nothing"
    );
    assert_eq!(spent_mixed, 10);
}

#[test]
fn wall_and_gate_repairs_pay_one_scrap_per_chunk_and_never_exceed_build_price_or_max_health() {
    // Wall: exactly 240 HP for 1 Scrap.
    let (mut world, mut map) = repair_test_world(1000);
    let site = open_interior_site(&map);
    let wall_max = building_spec(BuildingKind::Wall).max_health;
    let (wall, wall_entity) = spawn_damaged_completed(
        &mut world,
        &mut map,
        BuildingKind::Wall,
        site,
        wall_max - 240,
    );
    spawn_test_worker(
        &mut world,
        1,
        map.cell_center(GridPos::new(site.x, site.y + 5)),
        WorkerTask::Constructing {
            building: wall,
            resume: None,
        },
    );
    let scrap_before = world.resource::<TeamEconomy>().0[&TeamId(1)]
        .stockpile
        .scrap;
    step_construction(&mut world, &map, 10.0);
    let scrap_after = world.resource::<TeamEconomy>().0[&TeamId(1)]
        .stockpile
        .scrap;
    assert_eq!(
        world.get::<Health>(wall_entity).unwrap().current,
        wall_max,
        "the 240 HP Wall chunk restores exactly 240 HP"
    );
    assert_eq!(scrap_before - scrap_after, 1, "240 HP costs 1 Scrap");

    // Gate: 20 HP for 1 Scrap.
    let (mut world, mut map) = repair_test_world(1000);
    let site = open_interior_site(&map);
    let gate_max = building_spec(BuildingKind::Gate).max_health;
    let (gate, gate_entity) = spawn_damaged_completed(
        &mut world,
        &mut map,
        BuildingKind::Gate,
        site,
        gate_max - 40,
    );
    spawn_test_worker(
        &mut world,
        1,
        map.cell_center(GridPos::new(site.x, site.y + 5)),
        WorkerTask::Constructing {
            building: gate,
            resume: None,
        },
    );
    let scrap_before = world.resource::<TeamEconomy>().0[&TeamId(1)]
        .stockpile
        .scrap;
    step_construction(&mut world, &map, 1.0);
    let scrap_after = world.resource::<TeamEconomy>().0[&TeamId(1)]
        .stockpile
        .scrap;
    assert_eq!(
        world.get::<Health>(gate_entity).unwrap().current,
        gate_max - 20,
        "the 20 HP Gate chunk restores exactly 20 HP"
    );
    assert_eq!(scrap_before - scrap_after, 1, "20 HP costs 1 Scrap");

    // A full repair from 1 HP with a huge tick never spends past the build
    // price and never heals past max.
    for kind in [BuildingKind::Wall, BuildingKind::Gate] {
        let (mut world, mut map) = repair_test_world(1000);
        let site = open_interior_site(&map);
        let spec = building_spec(kind);
        let (id, entity) = spawn_damaged_completed(&mut world, &mut map, kind, site, 1);
        let worker = spawn_test_worker(
            &mut world,
            1,
            map.cell_center(GridPos::new(site.x, site.y + 5)),
            WorkerTask::Constructing {
                building: id,
                resume: None,
            },
        );
        let scrap_before = world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap;
        step_construction(&mut world, &map, 10_000.0);
        let scrap_after = world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap;
        let health = *world.get::<Health>(entity).unwrap();
        assert_eq!(health.current, spec.max_health, "{kind:?} healed past max");
        assert_eq!(
            scrap_before - scrap_after,
            spec.cost.scrap,
            "a full {kind:?} repair costs exactly its build price"
        );
        assert!(scrap_before - scrap_after <= spec.cost.scrap);
        assert!(
            world.get::<RepairProgress>(entity).is_none(),
            "a completed {kind:?} repair drops RepairProgress"
        );
        assert!(assigned_builders(&world, id).is_empty());
        assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    }
}

#[test]
fn failed_repair_payment_releases_builders_and_removes_progress() {
    let (mut world, mut map) = repair_test_world(1);
    let site = open_interior_site(&map);
    let gate_max = building_spec(BuildingKind::Gate).max_health;
    let (gate, gate_entity) = spawn_damaged_completed(
        &mut world,
        &mut map,
        BuildingKind::Gate,
        site,
        gate_max - 100,
    );
    let worker = spawn_test_worker(
        &mut world,
        1,
        map.cell_center(GridPos::new(site.x, site.y + 5)),
        WorkerTask::Constructing {
            building: gate,
            resume: None,
        },
    );

    step_construction(&mut world, &map, 2.0);

    assert_eq!(
        world.get::<Health>(gate_entity).unwrap().current,
        gate_max - 100 + 20,
        "only the one affordable 20 HP chunk was paid and applied"
    );
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        0
    );
    assert!(
        world.get::<RepairProgress>(gate_entity).is_none(),
        "a failed payment removes RepairProgress"
    );
    assert!(
        assigned_builders(&world, gate).is_empty(),
        "a failed payment releases the builders"
    );
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
}

#[test]
fn a_broke_team_never_staffs_a_repair_site_until_scrap_exists() {
    let (mut world, mut map) = repair_test_world(0);
    let site = open_interior_site(&map);
    let wall_max = building_spec(BuildingKind::Wall).max_health;
    let (wall, _) = spawn_damaged_completed(
        &mut world,
        &mut map,
        BuildingKind::Wall,
        site,
        wall_max - 20,
    );
    let worker = spawn_test_worker(
        &mut world,
        1,
        map.cell_center(GridPos::new(site.x, site.y + 5)),
        WorkerTask::Idle,
    );

    step_construction(&mut world, &map, 0.0);
    step_worker_sweep(&mut world, &mut map);

    assert!(
        assigned_builders(&world, wall).is_empty(),
        "a team with zero Scrap never staffs a repair site"
    );
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));

    world
        .resource_mut::<TeamEconomy>()
        .0
        .get_mut(&TeamId(1))
        .unwrap()
        .stockpile
        .scrap = 5;
    step_construction(&mut world, &map, 0.0);
    step_worker_sweep(&mut world, &mut map);
    assert_eq!(
        assigned_builders(&world, wall),
        vec![UnitId(1)],
        "the sweep restaffs the broke site once Scrap exists"
    );
}

#[test]
fn one_scrap_goes_to_the_lower_building_id_repair_site() {
    let (mut world, mut map) = repair_test_world(1);
    let interior = starting_wall_interior();
    let first_site = open_interior_site(&map);
    let second_site = GridPos::new(first_site.x + 10, first_site.y + 10);
    assert!(interior.contains(second_site) && map.is_walkable(second_site));
    let wall_max = building_spec(BuildingKind::Wall).max_health;
    let (first_id, first_entity) = spawn_damaged_completed(
        &mut world,
        &mut map,
        BuildingKind::Wall,
        first_site,
        wall_max - 500,
    );
    let (second_id, second_entity) = spawn_damaged_completed(
        &mut world,
        &mut map,
        BuildingKind::Wall,
        second_site,
        wall_max - 500,
    );
    assert!(first_id < second_id);
    spawn_test_worker(
        &mut world,
        1,
        map.cell_center(GridPos::new(first_site.x, first_site.y + 5)),
        WorkerTask::Constructing {
            building: first_id,
            resume: None,
        },
    );
    spawn_test_worker(
        &mut world,
        2,
        map.cell_center(GridPos::new(second_site.x, second_site.y + 5)),
        WorkerTask::Constructing {
            building: second_id,
            resume: None,
        },
    );

    step_construction(&mut world, &map, 10.0);

    assert_eq!(
        world.get::<Health>(first_entity).unwrap().current,
        wall_max - 500 + 240,
        "the lower BuildingId paid the one Scrap"
    );
    assert_eq!(
        world.get::<Health>(second_entity).unwrap().current,
        wall_max - 500,
        "the higher BuildingId's payment failed"
    );
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        0
    );
    assert_eq!(assigned_builders(&world, first_id), vec![UnitId(1)]);
    assert!(assigned_builders(&world, second_id).is_empty());
    assert!(world.get::<RepairProgress>(second_entity).is_none());
}

#[test]
fn non_repairable_construction_sites_and_team_two_are_never_repair_sites() {
    let (mut world, mut map) = repair_test_world(100);
    let base = open_interior_site(&map);
    let interior = starting_wall_interior();
    let bunkhouse_cell = base;
    let construction_cell = GridPos::new(base.x + 8, base.y);
    let enemy_cell = GridPos::new(base.x, base.y + 8);
    let wall_cell = GridPos::new(base.x + 8, base.y + 8);
    for cell in [construction_cell, enemy_cell, wall_cell] {
        assert!(interior.contains(cell) && map.is_walkable(cell));
    }

    let (bunkhouse, bunkhouse_entity) = spawn_damaged_completed(
        &mut world,
        &mut map,
        BuildingKind::Bunkhouse,
        bunkhouse_cell,
        100,
    );
    let construction_site = spawn_incomplete_site(
        &mut world,
        &mut map,
        BuildingId(1000),
        BuildingKind::Wall,
        construction_cell,
    );
    damage_building(&mut world, construction_site, 100);
    // Seal the construction site's perimeter so the sweep's construction pass
    // cannot consume the idle worker before the repair pass runs.
    for cell in Footprint::new(construction_cell, 1, 1).perimeter_cells() {
        map.set_blocked(cell, true);
    }
    let enemy = spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(2),
        BuildingKind::Wall,
        enemy_cell,
    );
    let enemy_entity = world.resource::<BuildingIndex>().entity(enemy).unwrap();
    damage_building(&mut world, enemy_entity, 100);
    let wall_max = building_spec(BuildingKind::Wall).max_health;
    let (wall, _) = spawn_damaged_completed(
        &mut world,
        &mut map,
        BuildingKind::Wall,
        wall_cell,
        wall_max - 20,
    );

    let sites = repair_sites_in_id_order(&world);
    assert_eq!(
        sites.iter().map(|(id, _, _)| *id).collect::<Vec<_>>(),
        vec![wall],
        "only the completed damaged Team-1 Wall is a repair site"
    );

    let idle = spawn_test_worker(
        &mut world,
        1,
        map.cell_center(GridPos::new(wall_cell.x, wall_cell.y + 4)),
        WorkerTask::Idle,
    );
    step_construction(&mut world, &map, 0.0);
    step_worker_sweep(&mut world, &mut map);
    assert_eq!(assigned_builders(&world, wall), vec![UnitId(1)]);
    assert!(assigned_builders(&world, bunkhouse).is_empty());
    assert!(assigned_builders(&world, BuildingId(1000)).is_empty());
    assert!(assigned_builders(&world, enemy).is_empty());
    assert!(matches!(
        world.get::<WorkerTask>(idle),
        Some(WorkerTask::ToConstruction { building, .. }) if *building == wall
    ));

    // Non-repairable kinds and Team 2 never heal even with working builders.
    spawn_test_worker(
        &mut world,
        2,
        map.cell_center(GridPos::new(bunkhouse_cell.x, bunkhouse_cell.y + 4)),
        WorkerTask::Constructing {
            building: bunkhouse,
            resume: None,
        },
    );
    let enemy_worker = spawn_unit(
        &mut world,
        UnitId(3),
        TeamId(2),
        map.cell_center(GridPos::new(enemy_cell.x, enemy_cell.y + 4)),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world.entity_mut(enemy_worker).insert((
        Carry::Empty,
        GatherProgress::default(),
        WorkerTask::Constructing {
            building: enemy,
            resume: None,
        },
    ));
    let bunkhouse_health = world.get::<Health>(bunkhouse_entity).unwrap().current;
    let enemy_health = world.get::<Health>(enemy_entity).unwrap().current;
    step_construction(&mut world, &map, 10.0);
    assert_eq!(
        world.get::<Health>(bunkhouse_entity).unwrap().current,
        bunkhouse_health,
        "non-repairable kinds never heal"
    );
    assert_eq!(
        world.get::<Health>(enemy_entity).unwrap().current,
        enemy_health,
        "Team-2 buildings never heal"
    );
}

#[test]
fn destroying_a_building_mid_repair_releases_its_builders() {
    let (mut world, mut map) = repair_test_world(100);
    let site = open_interior_site(&map);
    let wall_max = building_spec(BuildingKind::Wall).max_health;
    let (wall, wall_entity) = spawn_damaged_completed(
        &mut world,
        &mut map,
        BuildingKind::Wall,
        site,
        wall_max - 500,
    );
    let source = ResourceId(1);
    let source_cell = GridPos::new(site.x, site.y + 8);
    let worker_cell = GridPos::new(site.x, site.y + 5);
    let interior = starting_wall_interior();
    assert!(
        interior.contains(source_cell)
            && interior.contains(worker_cell)
            && map.is_walkable(source_cell)
            && map.is_walkable(worker_cell)
    );
    spawn_test_source(
        &mut world,
        &mut map,
        source,
        ResourceKind::Scrap,
        source_cell,
        100,
    );
    let worker = spawn_test_worker(
        &mut world,
        1,
        map.cell_center(worker_cell),
        WorkerTask::Constructing {
            building: wall,
            resume: Some(source),
        },
    );
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    assert!(
        world.get::<RepairProgress>(wall_entity).is_some(),
        "the Wall must have repair progress before it is destroyed"
    );

    destroy_building(&mut world, &mut map, wall_entity);

    assert!(
        world.resource::<BuildingIndex>().entity(wall).is_none(),
        "the destroyed building left the index"
    );
    assert!(assigned_builders(&world, wall).is_empty());
    match world.get::<WorkerTask>(worker) {
        Some(WorkerTask::ToSource {
            source: remembered, ..
        }) => {
            assert_eq!(*remembered, source);
        }
        other => panic!("destroyed repair site must release its builder to source: {other:?}"),
    }
}

// ---- Automatic Gate rebuilding -------------------------------------------

fn lose_city_gate(world: &mut World, map: &mut GridMap, gate_cell: GridPos) -> BuildingId {
    let (id, entity) = building_at_cell(world, gate_cell);
    destroy_building(world, map, entity);
    assert!(
        world.resource::<LostGates>().0.contains(&gate_cell),
        "destroyed completed Gate must be recorded in LostGates"
    );
    id
}

#[test]
fn lost_gate_rebuilds_for_30_scrap_with_idle_worker_and_no_same_tick_progress() {
    let (mut world, mut map) = survival_ring_world();
    world
        .resource_mut::<TeamEconomy>()
        .0
        .get_mut(&TeamId(1))
        .unwrap()
        .stockpile
        .scrap = 30;
    let gate_cell = starting_wall_gates()[0];
    let interior = starting_wall_interior();
    let beside = Footprint::new(gate_cell, 1, 1)
        .perimeter_cells()
        .into_iter()
        .find(|cell| interior.contains(*cell) && map.is_walkable(*cell))
        .expect("interior perimeter cell beside north gate");
    // Reposition existing worker 1 right beside the gate and make others busy.
    let worker = world
        .resource::<UnitIndex>()
        .iter()
        .find_map(|(_, entity)| {
            world
                .get::<Unit>(*entity)
                .is_some_and(|u| u.id == UnitId(1))
                .then_some(*entity)
        })
        .unwrap();
    world
        .entity_mut(worker)
        .insert(SimPosition::new(map.cell_center(beside)));
    let others: Vec<Entity> = world
        .resource::<UnitIndex>()
        .iter()
        .filter_map(|(id, entity)| (*id != UnitId(1)).then_some(*entity))
        .collect();
    for entity in others {
        world.entity_mut(entity).insert(WorkerTask::Gathering {
            source: ResourceId(1),
        });
    }
    let old_id = lose_city_gate(&mut world, &mut map, gate_cell);

    // Whole-second sweep runs after construction in step_tick.
    world.insert_resource(WaveState {
        elapsed: 0.99,
        ..WaveState::default()
    });
    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);

    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        0,
        "rebuild must charge 30 Scrap"
    );
    assert!(
        world.resource::<LostGates>().0.is_empty(),
        "placing the rebuilt Gate clears LostGates"
    );
    let (rebuilt_id, rebuilt_entity) = building_at_cell(&world, gate_cell);
    assert_ne!(rebuilt_id, old_id);
    assert!(world.get::<RebuiltGate>(rebuilt_entity).is_some());
    let building = world.get::<Building>(rebuilt_entity).unwrap();
    assert!(!building.construction.complete);
    assert_eq!(
        building.construction.progress_seconds, 0.0,
        "worker standing beside the newly placed Gate makes zero progress on the sweep tick"
    );
    assert!(matches!(
        world.get::<WorkerTask>(worker),
        Some(WorkerTask::ToConstruction { building, .. }) if *building == rebuilt_id
    ));

    // The very next tick transitions the adjacent builder to Constructing and advances progress.
    step_construction(&mut world, &map, SIM_STEP_SECONDS);
    assert!(
        world
            .get::<Building>(rebuilt_entity)
            .unwrap()
            .construction
            .progress_seconds
            > 0.0
    );
}

#[test]
fn lost_gate_rebuilds_with_gatherers_only_and_remembers_deposit() {
    let (mut world, mut map) = survival_ring_world();
    world
        .resource_mut::<TeamEconomy>()
        .0
        .get_mut(&TeamId(1))
        .unwrap()
        .stockpile
        .scrap = 30;
    let gate_cell = starting_wall_gates()[0];
    let interior = starting_wall_interior();
    let workers: Vec<Entity> = world
        .resource::<UnitIndex>()
        .iter()
        .filter_map(|(_, entity)| {
            world
                .get::<Unit>(*entity)
                .is_some_and(|u| u.team == TeamId(1) && u.kind == UnitKind::Worker)
                .then_some(*entity)
        })
        .collect();
    let source = ResourceId(1);
    for worker in &workers {
        world
            .entity_mut(*worker)
            .insert(WorkerTask::Gathering { source });
    }
    lose_city_gate(&mut world, &mut map, gate_cell);

    step_worker_sweep(&mut world, &mut map);

    let (rebuilt_id, rebuilt_entity) = building_at_cell(&world, gate_cell);
    let assigned: Vec<Entity> = workers
        .iter()
        .copied()
        .filter(|worker| {
            matches!(
                world.get::<WorkerTask>(*worker),
                Some(WorkerTask::ToConstruction {
                    building,
                    resume: Some(res),
                    ..
                }) if *building == rebuilt_id && *res == source
            )
        })
        .collect();
    assert!(
        !assigned.is_empty(),
        "gatherers must be called to rebuild a lost Gate while remembering their deposit"
    );
    for worker in &assigned {
        let order = world.get::<MoveOrder>(*worker).expect("builder move order");
        assert_eq!(order.confine, Some(interior));
    }
    // Move one builder straight to its slot and finish construction.
    let first = assigned[0];
    let slot = match world.get::<WorkerTask>(first).unwrap() {
        WorkerTask::ToConstruction { slot, .. } => *slot,
        other => panic!("unexpected task {other:?}"),
    };
    world
        .entity_mut(first)
        .insert(SimPosition::new(map.cell_center(slot)));
    let build_seconds = building_spec(BuildingKind::Gate).build_seconds as f32;
    step_construction(&mut world, &map, build_seconds);

    assert!(
        world
            .get::<Building>(rebuilt_entity)
            .unwrap()
            .construction
            .complete
    );
    assert!(
        world.get::<RebuiltGate>(rebuilt_entity).is_none(),
        "completed rebuilt Gate drops its marker"
    );
    assert!(matches!(
        world.get::<WorkerTask>(first),
        Some(WorkerTask::ToSource { source: resumed, .. }) if *resumed == source
    ));
}

#[test]
fn lost_gate_waits_for_scrap_and_for_a_unit_including_fog_hidden_enemy() {
    let (mut world, mut map) = survival_ring_world();
    world.insert_resource(VisibilityMap::default());
    let gate_cell = starting_wall_gates()[0];
    lose_city_gate(&mut world, &mut map, gate_cell);

    // Not enough Scrap: waits.
    world
        .resource_mut::<TeamEconomy>()
        .0
        .get_mut(&TeamId(1))
        .unwrap()
        .stockpile
        .scrap = 29;
    step_worker_sweep(&mut world, &mut map);
    assert!(map.is_walkable(gate_cell));
    assert_eq!(world.resource::<LostGates>().0, vec![gate_cell]);
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        29
    );

    // Enough Scrap, but a fog-hidden enemy stands on the cell: waits without displacing.
    world
        .resource_mut::<TeamEconomy>()
        .0
        .get_mut(&TeamId(1))
        .unwrap()
        .stockpile
        .scrap = 60;
    // Place an enemy on a lost inner Gate outside current Team-1 vision.
    let inner_cell = GridPos::new(
        starting_wall_interior().anchor.x + 2,
        starting_wall_interior().anchor.y + 2,
    );
    let inner_gate = spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::Gate,
        inner_cell,
    );
    let inner_entity = world
        .resource::<BuildingIndex>()
        .entity(inner_gate)
        .unwrap();
    destroy_building(&mut world, &mut map, inner_entity);
    world.remove_resource::<VisibilityMap>();
    world.insert_resource(VisibilityMap::default()); // nothing visible to Team 1
    refresh_visibility(&mut world, &map);
    // Keep only the inner gate on LostGates for this assertion; put enemy on it.
    world.insert_resource(LostGates(vec![inner_cell]));
    // Clear visibility again after checking: confirm cell is not visible if away from units/wall.
    let hidden_cell = {
        let interior = starting_wall_interior();
        let mut chosen = None;
        for y in (interior.anchor.y + 20)..(interior.anchor.y + 30) {
            for x in (interior.anchor.x + 20)..(interior.anchor.x + 30) {
                let c = GridPos::new(x, y);
                if map.is_walkable(c) && !visible_to(&world, TeamId(1), Footprint::new(c, 1, 1)) {
                    chosen = Some(c);
                    break;
                }
            }
            if chosen.is_some() {
                break;
            }
        }
        chosen.expect("unseen walkable cell inside city")
    };
    let hidden_gate = spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::Gate,
        hidden_cell,
    );
    // Rebuild VisibilityMap without the wall's vision or re-check using an explicit empty map.
    let hidden_entity = world
        .resource::<BuildingIndex>()
        .entity(hidden_gate)
        .unwrap();
    destroy_building(&mut world, &mut map, hidden_entity);
    world.insert_resource(LostGates(vec![hidden_cell]));
    // Force `hidden_cell` explored-but-not-visible by inserting a fresh VisibilityMap
    // and marking only `hidden_cell` explored (no vision refresh).
    world.insert_resource(VisibilityMap::default());
    crate::visibility::explore_area(
        &mut world,
        &map,
        TeamId(1),
        Footprint::new(hidden_cell, 1, 1),
    );
    assert!(!visible_to(
        &world,
        TeamId(1),
        Footprint::new(hidden_cell, 1, 1)
    ));
    let alien = spawn_unit(
        &mut world,
        UnitId(900),
        TeamId(2),
        map.cell_center(hidden_cell),
        UnitKind::Swarmer,
        unit_spec(UnitKind::Swarmer).speed,
    );
    step_worker_sweep(&mut world, &mut map);
    assert!(map.is_walkable(hidden_cell), "hidden alien blocks rebuild");
    assert_eq!(
        map.world_to_cell(world.get::<SimPosition>(alien).unwrap().current),
        hidden_cell,
        "rebuild must never displace a hidden enemy"
    );
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        60
    );
    assert_eq!(world.resource::<LostGates>().0, vec![hidden_cell]);

    // Move alien off the cell: rebuild proceeds immediately on the next sweep.
    world.entity_mut(alien).insert(SimPosition::new(
        map.cell_center(GridPos::new(hidden_cell.x + 2, hidden_cell.y)),
    ));
    step_worker_sweep(&mut world, &mut map);
    assert!(!map.is_walkable(hidden_cell));
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        30
    );
    assert!(world.resource::<LostGates>().0.is_empty());
}

#[test]
fn rebuilt_gate_destroyed_half_built_is_recorded_and_retried() {
    let (mut world, mut map) = survival_ring_world();
    world
        .resource_mut::<TeamEconomy>()
        .0
        .get_mut(&TeamId(1))
        .unwrap()
        .stockpile
        .scrap = 100;
    let gate_cell = starting_wall_gates()[0];
    lose_city_gate(&mut world, &mut map, gate_cell);

    step_worker_sweep(&mut world, &mut map);
    let (first_id, first_entity) = building_at_cell(&world, gate_cell);
    assert!(world.get::<RebuiltGate>(first_entity).is_some());
    assert!(
        !world
            .get::<Building>(first_entity)
            .unwrap()
            .construction
            .complete
    );

    destroy_building(&mut world, &mut map, first_entity);
    assert_eq!(
        world.resource::<LostGates>().0,
        vec![gate_cell],
        "destroying a half-built RebuiltGate must re-record its cell"
    );

    step_worker_sweep(&mut world, &mut map);
    let (second_id, second_entity) = building_at_cell(&world, gate_cell);
    assert_ne!(second_id, first_id);
    assert!(world.get::<RebuiltGate>(second_entity).is_some());
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        40
    );
}

#[test]
fn rebuilt_gate_placed_while_workers_outside_staffs_later_and_stays_confined() {
    let (mut world, mut map) = survival_ring_world();
    world
        .resource_mut::<TeamEconomy>()
        .0
        .get_mut(&TeamId(1))
        .unwrap()
        .stockpile
        .scrap = 60;
    let gate_cell = starting_wall_gates()[0];
    let interior = starting_wall_interior();
    let outside_near = GridPos::new(gate_cell.x, gate_cell.y - 1);
    let inside_far = GridPos::new(gate_cell.x, gate_cell.y + 12);
    assert!(!interior.contains(outside_near));
    assert!(interior.contains(inside_far));

    let workers: Vec<Entity> = world
        .resource::<UnitIndex>()
        .iter()
        .filter_map(|(_, entity)| {
            world
                .get::<Unit>(*entity)
                .is_some_and(|u| u.team == TeamId(1) && u.kind == UnitKind::Worker)
                .then_some(*entity)
        })
        .collect();
    for worker in &workers {
        world
            .entity_mut(*worker)
            .insert(SimPosition::new(map.cell_center(outside_near)));
        world.entity_mut(*worker).insert(WorkerTask::Gathering {
            source: ResourceId(1),
        });
    }
    lose_city_gate(&mut world, &mut map, gate_cell);

    // Every worker is outside: site is placed, nobody is assigned, outside workers stay put.
    step_worker_sweep(&mut world, &mut map);
    let (rebuilt_id, _) = building_at_cell(&world, gate_cell);
    assert!(assigned_builders(&world, rebuilt_id).is_empty());

    // Place one gatherer inside (far) and leave another idle outside (near).
    let inside_gatherer = workers[0];
    let outside_idle = workers[1];
    world
        .entity_mut(inside_gatherer)
        .insert(SimPosition::new(map.cell_center(inside_far)));
    world.entity_mut(outside_idle).insert(WorkerTask::Idle);
    step_worker_sweep(&mut world, &mut map);

    assert_eq!(
        world.get::<WorkerTask>(outside_idle),
        Some(&WorkerTask::Idle),
        "outside worker must never be pulled for automatic Gate rebuild"
    );
    match world.get::<WorkerTask>(inside_gatherer) {
        Some(WorkerTask::ToConstruction {
            building,
            slot,
            resume,
        }) => {
            assert_eq!(*building, rebuilt_id);
            assert!(interior.contains(*slot));
            assert_eq!(*resume, Some(ResourceId(1)));
        }
        other => panic!("expected inside gatherer to staff unstaffed rebuilt Gate, got {other:?}"),
    }
    assert_eq!(
        world.get::<MoveOrder>(inside_gatherer).unwrap().confine,
        Some(interior)
    );

    // Manual ResumeConstruction on the same rebuilt Gate is NOT confined.
    let outside_id = world.get::<Unit>(outside_idle).unwrap().id;
    let manual = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::ResumeConstruction {
            issuer: TeamId(1),
            workers: vec![outside_id],
            building: rebuilt_id,
        },
    );
    assert_eq!(manual.accepted_units, vec![outside_id]);
    assert_eq!(
        world.get::<MoveOrder>(outside_idle).unwrap().confine,
        None,
        "manual ResumeConstruction on a rebuilt Gate remains unconfined"
    );
}

#[test]
fn inner_city_gate_rebuilds_and_outside_city_gate_does_not() {
    let (mut world, mut map) = survival_ring_world();
    world
        .resource_mut::<TeamEconomy>()
        .0
        .get_mut(&TeamId(1))
        .unwrap()
        .stockpile
        .scrap = 100;
    let inner_cell = open_interior_site(&map);
    let city = starting_city_area();
    let outside_cell = GridPos::new(city.anchor.x - 5, city.anchor.y - 5);
    assert!(city.contains(inner_cell));
    assert!(!city.contains(outside_cell));
    assert!(map.is_walkable(outside_cell));

    let inner_gate = spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::Gate,
        inner_cell,
    );
    let outside_gate = spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::Gate,
        outside_cell,
    );
    let inner_entity = world
        .resource::<BuildingIndex>()
        .entity(inner_gate)
        .unwrap();
    let outside_entity = world
        .resource::<BuildingIndex>()
        .entity(outside_gate)
        .unwrap();
    destroy_building(&mut world, &mut map, inner_entity);
    destroy_building(&mut world, &mut map, outside_entity);

    step_worker_sweep(&mut world, &mut map);

    assert!(
        !map.is_walkable(inner_cell),
        "inner city Gate must be rebuilt"
    );
    assert!(
        map.is_walkable(outside_cell),
        "outside-city Gate must not be rebuilt"
    );
    assert_eq!(world.resource::<LostGates>().0, vec![outside_cell]);
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        70
    );
}
