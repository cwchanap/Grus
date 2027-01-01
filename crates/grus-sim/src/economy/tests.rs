use std::collections::HashSet;

use bevy::math::Vec2;

use super::*;
use crate::buildings::Building;
use crate::catalog::unit_spec;
use crate::commands::{
    PlayerCommand, UnitCommand, UnitCommandKind, apply_player_command, spawn_unit,
};
use crate::fixture::{MapFixture, RESOURCES, seed_skirmish};
use crate::heat::HeatState;
use crate::ids::IdAllocator;
use crate::movement::{SIM_STEP_SECONDS, step_movement};
use crate::visibility::{VisibilityMap, explored_by, refresh_visibility, visible_to};

fn test_economy(world: &mut World) {
    let mut economy = TeamEconomy::default();
    economy.insert_team(
        TeamId(1),
        ResourceStockpile {
            food: 200,
            scrap: 300,
            coal: 100,
            crystals: 0,
        },
    );
    world.insert_resource(economy);
}

fn spawn_worker(world: &mut World, id: UnitId, position: Vec2) -> Entity {
    let entity = spawn_unit(
        world,
        id,
        TeamId(1),
        position,
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world
        .entity_mut(entity)
        .insert((Carry::Empty, GatherProgress::default(), WorkerTask::Idle));
    entity
}

fn gather_command(issuer: TeamId, workers: Vec<UnitId>, source: ResourceId) -> PlayerCommand {
    PlayerCommand::Gather {
        issuer,
        workers,
        source,
    }
}

fn skirmish_world() -> (World, GridMap) {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    (world, map)
}

/// The authored human Research Center anchor — the public `TeamStart`
/// table's copy of the point `fixture::core_cell` offsets derive from —
/// for tests that park synthetic actors at fixed displacements from the
/// city so their route lengths survive a map-size change.
fn core_anchor() -> GridPos {
    MapFixture::team_starts()[0].research_center_anchor
}

/// Winter spending contract: `can_afford` is an immutable all-four-field
/// check; `try_spend` compares every field first and deducts all-or-nothing.
/// A failure on ANY currency leaves every field — not just the gated one —
/// untouched, so rejection can never partially charge.
#[test]
fn try_spend_is_atomic_across_all_four_fields() {
    let full = ResourceStockpile {
        food: 100,
        scrap: 100,
        coal: 100,
        crystals: 0,
    };
    for cost in [
        Cost {
            food: 200,
            scrap: 1,
            coal: 1,
            crystals: 0,
        },
        Cost {
            food: 1,
            scrap: 200,
            coal: 1,
            crystals: 0,
        },
        Cost {
            food: 1,
            scrap: 1,
            coal: 200,
            crystals: 0,
        },
        Cost {
            food: 1,
            scrap: 1,
            coal: 1,
            crystals: 1,
        },
    ] {
        let mut stock = full;
        assert!(!stock.can_afford(cost), "{cost:?} must be unaffordable");
        assert!(!stock.try_spend(cost), "{cost:?} must fail");
        assert_eq!(stock, full, "failed spend must not touch any field");
    }

    let mut stock = ResourceStockpile {
        food: 100,
        scrap: 100,
        coal: 100,
        crystals: 10,
    };
    let cost = Cost {
        food: 10,
        scrap: 20,
        coal: 30,
        crystals: 4,
    };
    // can_afford is read-only: it answers true and mutates nothing.
    assert!(stock.can_afford(cost));
    assert_eq!(
        stock,
        ResourceStockpile {
            food: 100,
            scrap: 100,
            coal: 100,
            crystals: 10,
        },
        "can_afford mutated the stockpile"
    );
    assert!(stock.try_spend(cost));
    assert_eq!(
        stock,
        ResourceStockpile {
            food: 90,
            scrap: 80,
            coal: 70,
            crystals: 6,
        }
    );
}

/// Opts the skirmish world into runtime fog and stamps the initial reveal.
fn reveal(world: &mut World, map: &GridMap) {
    world.insert_resource(VisibilityMap::default());
    refresh_visibility(world, map);
}

#[test]
fn gather_assigns_four_workers_unique_immediate_slots() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    test_economy(&mut world);
    world.insert_resource(IdAllocator::new(5, 1, 2));
    for id in 1..=4 {
        let offset = id - 1;
        spawn_worker(
            &mut world,
            UnitId(id),
            Vec2::new(
                10.5 + (offset % 2) as f32 * 4.0,
                10.5 + (offset / 2) as f32 * 4.0,
            ),
        );
    }
    let source = spawn_resource_source(
        &mut world,
        &mut map,
        ResourceId(1),
        ResourceKind::Scrap,
        GridPos::new(12, 12),
        400,
    );
    let footprint = world.get::<Footprint>(source).copied().unwrap();

    // A normal Move onto the blocked source center stays Unreachable.
    let source_center = map.cell_center(GridPos::new(12, 12));
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Units(UnitCommand {
            issuer: TeamId(1),
            units: vec![UnitId(1), UnitId(2), UnitId(3), UnitId(4)],
            kind: UnitCommandKind::Move {
                target: source_center,
            },
        }),
    );
    assert_eq!(outcome.accepted_units, Vec::<UnitId>::new());
    assert_eq!(outcome.rejected_units.len(), 4);
    assert!(
        outcome
            .rejected_units
            .iter()
            .all(|(_, reason)| *reason == RejectReason::Unreachable)
    );

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(
            TeamId(1),
            vec![UnitId(4), UnitId(3), UnitId(2), UnitId(1)],
            ResourceId(1),
        ),
    );
    assert_eq!(
        outcome.accepted_units,
        vec![UnitId(1), UnitId(2), UnitId(3), UnitId(4)]
    );
    assert!(outcome.rejected_units.is_empty());

    let index = world.resource::<UnitIndex>();
    let mut slots = HashSet::new();
    for id in 1..=4 {
        let entity = index.entity(UnitId(id)).unwrap();
        let WorkerTask::ToSource { source, slot } = world.get::<WorkerTask>(entity).unwrap() else {
            panic!("expected ToSource for {id:?}");
        };
        assert_eq!(*source, ResourceId(1));
        assert!(map.is_walkable(*slot), "slot {slot:?} is not walkable");
        assert!(footprint.is_immediately_adjacent(*slot));
        slots.insert(*slot);
    }
    assert_eq!(slots.len(), 4, "all four ToSource slots must be unique");
}

#[test]
fn gather_beyond_perimeter_capacity_rejects_as_crowded() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    test_economy(&mut world);
    world.insert_resource(IdAllocator::new(10, 1, 2));
    let footprint = Footprint::new(GridPos::new(12, 12), 1, 1);
    for (index, cell) in footprint.perimeter_cells().into_iter().enumerate() {
        spawn_worker(&mut world, UnitId(index as u32 + 1), map.cell_center(cell));
    }
    let outsider = spawn_worker(&mut world, UnitId(9), Vec2::new(2.5, 2.5));
    spawn_resource_source(
        &mut world,
        &mut map,
        ResourceId(1),
        ResourceKind::Scrap,
        GridPos::new(12, 12),
        400,
    );

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(TeamId(1), (1..=9).map(UnitId).collect(), ResourceId(1)),
    );

    assert_eq!(outcome.accepted_units.len(), 8);
    assert_eq!(
        outcome.rejected_units,
        vec![(UnitId(9), RejectReason::Crowded)]
    );
    let slots: HashSet<GridPos> = (1..=8)
        .map(|id| {
            let entity = world.resource::<UnitIndex>().entity(UnitId(id)).unwrap();
            match world.get::<WorkerTask>(entity).unwrap() {
                WorkerTask::ToSource { slot, .. } => *slot,
                other => panic!("expected ToSource, got {other:?}"),
            }
        })
        .collect();
    assert_eq!(slots.len(), 8, "accepted workers keep unique slots");
    assert_eq!(world.get::<WorkerTask>(outsider), Some(&WorkerTask::Idle));
}

#[test]
fn gather_while_holding_deposits_first_then_gathers_the_requested_source() {
    let (mut world, mut map) = skirmish_world();

    let worker = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    // Park the worker away from both the ration cache and the Research
    // Center so the deposit leg is a real walk — the anchor-relative
    // offset keeps that authored displacement on any map size.
    let anchor = core_anchor();
    world.entity_mut(worker).insert(SimPosition::new(
        map.cell_center(GridPos::new(anchor.x - 42, anchor.y - 4)),
    ));
    world.entity_mut(worker).insert(Carry::Holding {
        kind: ResourceKind::Scrap,
        amount: NonZeroU32::new(6).unwrap(),
    });

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(TeamId(1), vec![UnitId(1)], ResourceId(1)),
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    match world.get::<WorkerTask>(worker).unwrap() {
        WorkerTask::ToDropoff {
            source, dropoff, ..
        } => {
            assert_eq!(*source, ResourceId(1));
            assert_eq!(
                *dropoff,
                BuildingId(1),
                "carrying workers route to the starting Research Center first"
            );
        }
        other => panic!("expected ToDropoff, got {other:?}"),
    }

    // Nothing is deposited while the worker is still walking.
    for _ in 0..10 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
    }
    let state = &world.resource::<TeamEconomy>().0[&TeamId(1)];
    assert_eq!(state.stockpile.scrap, 300);

    for _ in 0..600 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
        if world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap
            == 306
        {
            break;
        }
    }
    let state = &world.resource::<TeamEconomy>().0[&TeamId(1)];
    assert_eq!(state.stockpile.scrap, 306);
    assert_eq!(state.stockpile.food, 200, "no Food before gathering begins");
    assert_eq!(world.get::<Carry>(worker), Some(&Carry::Empty));
    match world.get::<WorkerTask>(worker).unwrap() {
        WorkerTask::ToSource { source, slot } => {
            assert_eq!(*source, ResourceId(1));
            let source_cell = RESOURCES
                .iter()
                .find(|spawn| spawn.id == ResourceId(1))
                .expect("the authored ration cache")
                .cell;
            assert!(
                Footprint::new(source_cell, 1, 1).is_immediately_adjacent(*slot),
                "worker routes to the ration-cache slot after depositing"
            );
        }
        other => panic!("expected ToSource after deposit, got {other:?}"),
    }
}

#[test]
fn ten_gather_ticks_transfer_one_whole_food() {
    let (mut world, mut map) = skirmish_world();

    let worker = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    // Park the worker next to the authored 600-Food ration cache.
    let food_cell = RESOURCES
        .iter()
        .find(|spawn| spawn.id == ResourceId(1))
        .expect("the authored ration cache")
        .cell;
    world.entity_mut(worker).insert(SimPosition::new(
        map.cell_center(GridPos::new(food_cell.x - 1, food_cell.y)),
    ));

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(TeamId(1), vec![UnitId(1)], ResourceId(1)),
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);

    for _ in 0..400 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        if world.get::<MoveOrder>(worker).is_none() {
            break;
        }
    }
    assert!(world.get::<MoveOrder>(worker).is_none(), "never arrived");

    step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::Gathering { .. })
        ),
        "arrival must transition into Gathering"
    );

    for _ in 0..10 {
        step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
    }

    assert_eq!(
        world.get::<Carry>(worker),
        Some(&Carry::Holding {
            kind: ResourceKind::Food,
            amount: NonZeroU32::new(1).unwrap(),
        })
    );
    let source_entity = world
        .resource::<ResourceIndex>()
        .entity(ResourceId(1))
        .unwrap();
    assert_eq!(
        world
            .get::<ResourceSource>(source_entity)
            .unwrap()
            .remaining,
        crate::catalog::resource_amount(ResourceKind::Food) - 1
    );
}

#[test]
fn rejected_gather_preserves_the_previous_task_and_route() {
    let (mut world, mut map) = skirmish_world();

    let worker = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(TeamId(1), vec![UnitId(1)], ResourceId(3)),
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    let old_task = world.get::<WorkerTask>(worker).unwrap().clone();
    let old_route = world.get::<MoveOrder>(worker).unwrap().waypoints.clone();

    // Unknown source: the whole command rejects before any cancellation.
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(TeamId(1), vec![UnitId(1)], ResourceId(99)),
    );
    assert_eq!(outcome.reject, Some(RejectReason::SourceMissing));
    assert_eq!(world.get::<WorkerTask>(worker), Some(&old_task));
    assert_eq!(world.get::<MoveOrder>(worker).unwrap().waypoints, old_route);
}

#[test]
fn depleted_source_despawns_unblocks_and_the_worker_deposits_then_moves_on() {
    let (mut world, mut map) = skirmish_world();

    let worker = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    // A tiny finite scrap source next to the worker's parked spot. Both
    // cells derive from the city anchor — the deposit walk to the
    // dropoff keeps its authored length inside the 400-tick budget on any
    // map size.
    let anchor = core_anchor();
    let source_cell = GridPos::new(anchor.x - 49, anchor.y - 3);
    let park_cell = GridPos::new(anchor.x - 49, anchor.y - 4);
    let source = spawn_resource_source(
        &mut world,
        &mut map,
        ResourceId(50),
        ResourceKind::Scrap,
        source_cell,
        2,
    );
    world
        .entity_mut(worker)
        .insert(SimPosition::new(map.cell_center(park_cell)));

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(TeamId(1), vec![UnitId(1)], ResourceId(50)),
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);

    for _ in 0..400 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        if world.get::<MoveOrder>(worker).is_none() {
            break;
        }
    }
    step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
    for _ in 0..30 {
        step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
        if matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::ToDropoff { .. })
        ) {
            break;
        }
    }
    // The last unit drained the source: despawned, unblocked, and the
    // worker delivers the final carry.
    assert_eq!(
        world.resource::<ResourceIndex>().entity(ResourceId(50)),
        None,
        "depleted source must leave the index"
    );
    assert!(
        world.get::<ResourceSource>(source).is_none(),
        "entity despawned"
    );
    assert!(map.is_walkable(source_cell), "footprint unblocked");
    assert_eq!(
        world.get::<Carry>(worker),
        Some(&Carry::Holding {
            kind: ResourceKind::Scrap,
            amount: NonZeroU32::new(2).unwrap(),
        })
    );

    // The final load is delivered, then the worker walks on to another scrap
    // source instead of idling.
    for _ in 0..400 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
        if matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::ToSource { .. })
        ) {
            break;
        }
    }
    assert_eq!(world.get::<Carry>(worker), Some(&Carry::Empty));
    let state = &world.resource::<TeamEconomy>().0[&TeamId(1)];
    assert_eq!(
        state.stockpile,
        ResourceStockpile {
            food: 200,
            scrap: 302,
            coal: 150,
            crystals: 0,
        }
    );
    let Some(WorkerTask::ToSource { source, .. }) = world.get::<WorkerTask>(worker).cloned() else {
        panic!("the worker should move on to the next source");
    };
    assert_ne!(source, ResourceId(50));
    let next = world
        .resource::<ResourceIndex>()
        .entity(source)
        .expect("the next source is live");
    assert_eq!(
        world.get::<ResourceSource>(next).unwrap().kind,
        ResourceKind::Scrap,
        "a worker only moves on to the kind that ran dry"
    );
}

#[test]
fn worker_idles_when_no_other_source_of_the_kind_remains() {
    let (mut world, mut map) = skirmish_world();

    // Drop every scrap source but one tiny node next to the worker.
    let others: Vec<(ResourceId, Entity)> = world
        .resource::<ResourceIndex>()
        .iter()
        .map(|(id, entity)| (*id, *entity))
        .filter(|(_, entity)| {
            world
                .get::<ResourceSource>(*entity)
                .is_some_and(|source| source.kind == ResourceKind::Scrap)
        })
        .collect();
    for (id, entity) in others {
        for cell in world.get::<Footprint>(entity).unwrap().cells() {
            map.set_blocked(cell, false);
        }
        world.resource_mut::<ResourceIndex>().remove(id);
        world.despawn(entity);
    }
    let worker = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    // The surviving node keeps the same city-relative displacement as the
    // depleted-source test so its harvest-and-deposit loop fits the tick
    // budget on any map size.
    let anchor = core_anchor();
    let source_cell = GridPos::new(anchor.x - 49, anchor.y - 3);
    spawn_resource_source(
        &mut world,
        &mut map,
        ResourceId(50),
        ResourceKind::Scrap,
        source_cell,
        2,
    );
    world.entity_mut(worker).insert(SimPosition::new(
        map.cell_center(GridPos::new(anchor.x - 49, anchor.y - 4)),
    ));
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(TeamId(1), vec![UnitId(1)], ResourceId(50)),
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);

    for _ in 0..2000 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
        if world
            .resource::<ResourceIndex>()
            .entity(ResourceId(50))
            .is_none()
            && world.get::<WorkerTask>(worker) == Some(&WorkerTask::Idle)
        {
            break;
        }
    }
    assert!(
        world
            .resource::<ResourceIndex>()
            .entity(ResourceId(50))
            .is_none(),
        "the only source must actually be harvested out"
    );
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap,
        302,
        "the final load reached the stockpile"
    );
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    assert_eq!(world.get::<Carry>(worker), Some(&Carry::Empty));
}

#[test]
fn walled_in_gatherer_idles_through_cleanup_preserving_carry() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    test_economy(&mut world);

    // A standalone finite Food source, plus a Research Center drop-off.
    spawn_resource_source(
        &mut world,
        &mut map,
        ResourceId(1),
        ResourceKind::Food,
        GridPos::new(4, 16),
        400,
    );
    let research_center = world
        .spawn((
            Building {
                id: BuildingId(2),
                team: TeamId(1),
                kind: crate::catalog::BuildingKind::ResearchCenter,
                construction: crate::buildings::ConstructionState {
                    progress_seconds: 0.0,
                    complete: true,
                },
            },
            Footprint::new(GridPos::new(16, 16), 4, 4),
            Dropoff { team: TeamId(1) },
        ))
        .id();
    world
        .get_resource_or_insert_with(BuildingIndex::default)
        .insert(BuildingId(2), research_center);

    // The gatherer sits walled in with a full carry, so its drop-off route
    // is impossible.
    let worker = spawn_worker(&mut world, UnitId(1), map.cell_center(GridPos::new(4, 4)));
    for cell in [
        GridPos::new(3, 3),
        GridPos::new(4, 3),
        GridPos::new(5, 3),
        GridPos::new(3, 4),
        GridPos::new(5, 4),
        GridPos::new(3, 5),
        GridPos::new(4, 5),
        GridPos::new(5, 5),
    ] {
        map.set_blocked(cell, true);
    }
    world.entity_mut(worker).insert((
        WorkerTask::Gathering {
            source: ResourceId(1),
        },
        Carry::Holding {
            kind: ResourceKind::Food,
            amount: NonZeroU32::new(10).unwrap(),
        },
        GatherProgress::default(),
    ));

    step_economy(&mut world, &mut map, SIM_STEP_SECONDS);

    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    assert!(world.get::<MoveOrder>(worker).is_none());
    assert_eq!(
        world.get::<Carry>(worker),
        Some(&Carry::Holding {
            kind: ResourceKind::Food,
            amount: NonZeroU32::new(10).unwrap(),
        }),
        "cleanup never discards Carry"
    );
    assert_eq!(
        world.resource::<LastRouteReject>().0.get(&TeamId(1)),
        Some(&RejectReason::Unreachable),
        "typed code recorded for bridge feedback"
    );
}

/// The feedback slot is team-aware: a Team-2 worker's route failure records
/// under Team 2 and never overwrites a pending Team-1 reject (the bridge
/// drains Team 1 only).
#[test]
fn route_reject_feedback_is_team_aware() {
    let mut world = World::new();
    let map = GridMap::new(16, 16);
    test_economy(&mut world);

    let team_one = spawn_worker(&mut world, UnitId(1), map.cell_center(GridPos::new(2, 2)));
    let team_two = spawn_worker(&mut world, UnitId(2), map.cell_center(GridPos::new(4, 2)));
    world.entity_mut(team_two).insert(Unit {
        id: UnitId(2),
        team: TeamId(2),
        kind: UnitKind::Worker,
        speed: 6.0,
    });

    idle_worker_on_route_failure(&mut world, team_one, RejectReason::Unreachable);
    idle_worker_on_route_failure(&mut world, team_two, RejectReason::Crowded);

    let rejects = &world.resource::<LastRouteReject>().0;
    assert_eq!(rejects.get(&TeamId(1)), Some(&RejectReason::Unreachable));
    assert_eq!(rejects.get(&TeamId(2)), Some(&RejectReason::Crowded));

    // The latest failure per team wins.
    idle_worker_on_route_failure(&mut world, team_one, RejectReason::Unreachable);
    assert_eq!(
        world.resource::<LastRouteReject>().0.get(&TeamId(1)),
        Some(&RejectReason::Unreachable)
    );
}

/// Ordering must measure each drop-off's geometric center, not its anchor
/// cell. Worker at (10.5, 44.5): the 4×4 Research Center's anchor cell center
/// (12.5, 46.5) is 8 units² away while the 2×2 Depot's anchor cell
/// center (13.5, 44.5) is 9 — anchor-based sorting picks the Research Center.
/// Geometric centers are (14, 48) at 24.5 vs (14, 45) at 12.5: the
/// Depot is truly nearer and must win.
#[test]
fn nearest_dropoff_orders_by_geometric_center_not_anchor() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 64);
    test_economy(&mut world);

    let research_center = world
        .spawn((
            Building {
                id: BuildingId(1),
                team: TeamId(1),
                kind: crate::catalog::BuildingKind::ResearchCenter,
                construction: crate::buildings::ConstructionState {
                    progress_seconds: 0.0,
                    complete: true,
                },
            },
            Footprint::new(GridPos::new(12, 46), 4, 4),
            Dropoff { team: TeamId(1) },
        ))
        .id();
    world
        .get_resource_or_insert_with(BuildingIndex::default)
        .insert(BuildingId(1), research_center);
    let depot = world
        .spawn((
            Building {
                id: BuildingId(2),
                team: TeamId(1),
                kind: crate::catalog::BuildingKind::Depot,
                construction: crate::buildings::ConstructionState {
                    progress_seconds: 0.0,
                    complete: true,
                },
            },
            Footprint::new(GridPos::new(13, 44), 2, 2),
            Dropoff { team: TeamId(1) },
        ))
        .id();
    world
        .get_resource_or_insert_with(BuildingIndex::default)
        .insert(BuildingId(2), depot);
    for cell in Footprint::new(GridPos::new(12, 46), 4, 4)
        .cells()
        .into_iter()
        .chain(Footprint::new(GridPos::new(13, 44), 2, 2).cells())
    {
        map.set_blocked(cell, true);
    }

    let worker = spawn_worker(&mut world, UnitId(1), Vec2::new(10.5, 44.5));
    let used = seed_used_excluding(&world, &map, worker);

    let (dropoff, slot, _) = nearest_reachable_dropoff(&world, &map, worker, &used)
        .expect("a reachable drop-off exists");

    assert_eq!(
        dropoff,
        BuildingId(2),
        "the truly nearer Depot must win over the anchor-nearer Research Center"
    );
    assert!(
        Footprint::new(GridPos::new(13, 44), 2, 2).is_immediately_adjacent(slot),
        "assigned slot {slot:?} is on the Depot perimeter"
    );
}

/// Exact distance ties break on `BuildingId`, never on `BuildingIndex`'s
/// arbitrary `HashMap` iteration order. Worker at (10.5, 10.5): the left
/// Depot's geometric center (9, 10) and the right one's (12, 10) are
/// both exactly 2.5 units² away, so the lower id must win every run. The
/// higher id is inserted first so insertion order alone cannot explain
/// the outcome.
#[test]
fn nearest_dropoff_breaks_distance_ties_on_building_id() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 64);
    test_economy(&mut world);

    for (id, anchor) in [
        (BuildingId(2), GridPos::new(8, 9)),
        (BuildingId(1), GridPos::new(11, 9)),
    ] {
        let depot = world
            .spawn((
                Building {
                    id,
                    team: TeamId(1),
                    kind: crate::catalog::BuildingKind::Depot,
                    construction: crate::buildings::ConstructionState {
                        progress_seconds: 0.0,
                        complete: true,
                    },
                },
                Footprint::new(anchor, 2, 2),
                Dropoff { team: TeamId(1) },
            ))
            .id();
        world
            .get_resource_or_insert_with(BuildingIndex::default)
            .insert(id, depot);
        for cell in Footprint::new(anchor, 2, 2).cells() {
            map.set_blocked(cell, true);
        }
    }

    let worker = spawn_worker(&mut world, UnitId(1), Vec2::new(10.5, 10.5));
    let used = seed_used_excluding(&world, &map, worker);

    let (dropoff, slot, _) = nearest_reachable_dropoff(&world, &map, worker, &used)
        .expect("a reachable drop-off exists");

    assert_eq!(
        dropoff,
        BuildingId(1),
        "the lower BuildingId must win an exact distance tie"
    );
    assert!(
        Footprint::new(GridPos::new(11, 9), 2, 2).is_immediately_adjacent(slot),
        "assigned slot {slot:?} is on the winning Depot perimeter"
    );
}

#[test]
fn gather_rejects_foreign_and_non_worker_workers_without_touching_them() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    test_economy(&mut world);
    world.insert_resource(IdAllocator::new(10, 1, 2));
    let worker = spawn_worker(&mut world, UnitId(1), Vec2::new(8.5, 8.5));
    let guard = spawn_unit(
        &mut world,
        UnitId(8),
        TeamId(1),
        Vec2::new(10.5, 8.5),
        UnitKind::Guard,
        6.0,
    );
    let foreign = spawn_unit(
        &mut world,
        UnitId(9),
        TeamId(2),
        Vec2::new(2.5, 2.5),
        UnitKind::Worker,
        6.0,
    );
    spawn_resource_source(
        &mut world,
        &mut map,
        ResourceId(1),
        ResourceKind::Scrap,
        GridPos::new(12, 12),
        400,
    );
    // Observable state on the rejected workers: "without touching them"
    // means both task and move order must survive the command verbatim.
    world.entity_mut(guard).insert((
        WorkerTask::Gathering {
            source: ResourceId(1),
        },
        MoveOrder {
            waypoints: vec![map.cell_center(GridPos::new(18, 6))],
            next: 0,
            goal: GridPos::new(18, 6),
            map_revision: map.revision(),
            last_failed_replan: None,
            confine: None,
        },
    ));
    world.entity_mut(foreign).insert((
        WorkerTask::ToDropoff {
            source: ResourceId(1),
            dropoff: BuildingId(1),
            slot: GridPos::new(3, 3),
        },
        MoveOrder {
            waypoints: vec![map.cell_center(GridPos::new(3, 3))],
            next: 0,
            goal: GridPos::new(3, 3),
            map_revision: map.revision(),
            last_failed_replan: None,
            confine: None,
        },
    ));

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(
            TeamId(1),
            vec![UnitId(9), UnitId(8), UnitId(1)],
            ResourceId(1),
        ),
    );

    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    assert_eq!(
        outcome.rejected_units,
        vec![
            (UnitId(8), RejectReason::NotWorker),
            (UnitId(9), RejectReason::NotOwned),
        ]
    );
    assert_eq!(
        world.get::<WorkerTask>(guard),
        Some(&WorkerTask::Gathering {
            source: ResourceId(1)
        }),
        "the rejected non-worker keeps its old task"
    );
    assert_eq!(
        world.get::<MoveOrder>(guard).map(|order| order.goal),
        Some(GridPos::new(18, 6)),
        "the rejected non-worker keeps its old move order"
    );
    assert_eq!(
        world.get::<WorkerTask>(foreign),
        Some(&WorkerTask::ToDropoff {
            source: ResourceId(1),
            dropoff: BuildingId(1),
            slot: GridPos::new(3, 3),
        }),
        "the rejected foreign worker keeps its old task"
    );
    assert_eq!(
        world.get::<MoveOrder>(foreign).map(|order| order.goal),
        Some(GridPos::new(3, 3)),
        "the rejected foreign worker keeps its old move order"
    );
    match world.get::<WorkerTask>(worker).unwrap() {
        WorkerTask::ToSource { source, .. } => assert_eq!(*source, ResourceId(1)),
        other => panic!("expected ToSource, got {other:?}"),
    }
}

/// Fog knowledge gate: a guessed ResourceId on unexplored ground answers
/// exactly like an absent id — distinct rejects would let a caller probe
/// ids to discover unexplored sources.
#[test]
fn gather_rejects_an_unexplored_standalone_source() {
    let (mut world, mut map) = skirmish_world();
    reveal(&mut world, &map);
    // The northwest expansion coal (RESOURCES id 13) starts unexplored.
    let coal_cell = RESOURCES
        .iter()
        .find(|spawn| spawn.id == ResourceId(13))
        .expect("the authored expansion coal")
        .cell;
    assert!(
        !explored_by(&world, TeamId(1), coal_cell),
        "the northern expansion coal starts unexplored"
    );

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(TeamId(1), vec![UnitId(1)], ResourceId(13)),
    );

    assert_eq!(outcome.reject, Some(RejectReason::SourceMissing));
    assert!(outcome.accepted_units.is_empty());
}

/// Fog knowledge gate: standalone sources are static map contents — once
/// explored they stay gatherable even after current vision is lost.
#[test]
fn explored_source_stays_gatherable_after_vision_is_lost() {
    let (mut world, mut map) = skirmish_world();
    reveal(&mut world, &map);

    // Scout the northern expansion coal, then return home: the source stays
    // known but falls out of current vision. Scout/home cells keep fixed
    // offsets from the authored source cell so the fog geometry follows it.
    let coal_cell = RESOURCES
        .iter()
        .find(|spawn| spawn.id == ResourceId(13))
        .expect("the authored expansion coal")
        .cell;
    let scout_cell = GridPos::new(coal_cell.x, coal_cell.y + 3);
    let home_cell = GridPos::new(coal_cell.x - 25, coal_cell.y + 3);
    let worker = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    world
        .entity_mut(worker)
        .insert(SimPosition::new(map.cell_center(scout_cell)));
    refresh_visibility(&mut world, &map);
    world
        .entity_mut(worker)
        .insert(SimPosition::new(map.cell_center(home_cell)));
    refresh_visibility(&mut world, &map);
    assert!(explored_by(&world, TeamId(1), coal_cell));
    assert!(!visible_to(&world, TeamId(1), coal_cell));

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(TeamId(1), vec![UnitId(1)], ResourceId(13)),
    );

    assert_eq!(
        outcome.reject, None,
        "explored knowledge survives lost vision: {outcome:?}"
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    assert!(matches!(
        world.get::<WorkerTask>(worker),
        Some(WorkerTask::ToSource {
            source: ResourceId(13),
            ..
        })
    ));
}

#[test]
fn gather_replaces_an_active_move_order_and_frees_its_goal() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    test_economy(&mut world);
    world.insert_resource(IdAllocator::new(10, 1, 2));
    let worker = spawn_worker(&mut world, UnitId(1), Vec2::new(8.5, 8.5));
    let old_goal = GridPos::new(18, 6);
    world.entity_mut(worker).insert(MoveOrder {
        waypoints: vec![map.cell_center(old_goal)],
        next: 0,
        goal: old_goal,
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });
    spawn_resource_source(
        &mut world,
        &mut map,
        ResourceId(1),
        ResourceKind::Scrap,
        GridPos::new(12, 12),
        400,
    );

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(TeamId(1), vec![UnitId(1)], ResourceId(1)),
    );

    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    match world.get::<WorkerTask>(worker).unwrap() {
        WorkerTask::ToSource { source, slot } => {
            assert_eq!(*source, ResourceId(1));
            assert_ne!(
                *slot, old_goal,
                "the stale move goal is not reused as the gather slot"
            );
        }
        other => panic!("expected ToSource, got {other:?}"),
    }
    let order = world.get::<MoveOrder>(worker).expect("fresh order");
    assert_ne!(
        order.goal, old_goal,
        "the gather route replaces, not keeps, the old one"
    );

    // The released goal is claimable again by the next move command.
    let late = spawn_worker(&mut world, UnitId(2), Vec2::new(8.5, 10.5));
    let old_goal_center = map.cell_center(old_goal);
    let late_outcome = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Units(UnitCommand {
            issuer: TeamId(1),
            units: vec![UnitId(2)],
            kind: UnitCommandKind::Move {
                target: old_goal_center,
            },
        }),
    );
    assert_eq!(late_outcome.accepted_units, vec![UnitId(2)]);
    assert_eq!(
        world.get::<MoveOrder>(late).unwrap().goal,
        old_goal,
        "the released goal is claimable again"
    );
}

#[test]
fn deposits_bank_into_the_matching_stockpile_arm() {
    let (mut world, mut map) = skirmish_world();

    let worker = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    // Same city-relative park-away displacement as the holding-deposit
    // test: the deposit leg stays a real walk of authored length.
    let anchor = core_anchor();
    world.entity_mut(worker).insert(SimPosition::new(
        map.cell_center(GridPos::new(anchor.x - 42, anchor.y - 4)),
    ));
    world.entity_mut(worker).insert(Carry::Holding {
        kind: ResourceKind::Coal,
        amount: NonZeroU32::new(7).unwrap(),
    });

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(TeamId(1), vec![UnitId(1)], ResourceId(1)),
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);

    // Deposit order: the carried coal banks on arrival at the research-center
    // drop-off, then one food gather cycle banks food. The loop polls
    // movement + economy until both have landed in their stockpile arms.
    for _ in 0..4000 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
        let state = &world.resource::<TeamEconomy>().0[&TeamId(1)];
        if state.stockpile.coal == 157 && state.stockpile.food == 210 {
            break;
        }
    }
    let state = &world.resource::<TeamEconomy>().0[&TeamId(1)];
    assert_eq!(state.stockpile.coal, 157, "carried coal banks in full");
    assert_eq!(state.stockpile.food, 210, "a gather cycle banks ten food");
    assert_eq!(state.stockpile.scrap, 300, "scrap stays untouched");
    assert_eq!(world.get::<Carry>(worker), Some(&Carry::Empty));
}

#[test]
fn deposited_workers_route_back_to_their_finite_source() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    test_economy(&mut world);

    // A standalone finite Food source, plus a Research Center drop-off. Finite
    // nodes keep no exclusive holder: every worker returning from a deposit
    // routes back to the node while it has remaining yield.
    spawn_resource_source(
        &mut world,
        &mut map,
        ResourceId(1),
        ResourceKind::Food,
        GridPos::new(4, 16),
        400,
    );
    let research_center = world
        .spawn((
            Building {
                id: BuildingId(2),
                team: TeamId(1),
                kind: crate::catalog::BuildingKind::ResearchCenter,
                construction: crate::buildings::ConstructionState {
                    progress_seconds: 0.0,
                    complete: true,
                },
            },
            Footprint::new(GridPos::new(16, 16), 4, 4),
            Dropoff { team: TeamId(1) },
        ))
        .id();
    world
        .get_resource_or_insert_with(BuildingIndex::default)
        .insert(BuildingId(2), research_center);

    // The first worker deposits at the Research Center and routes back to the
    // source it was working.
    let first = spawn_worker(&mut world, UnitId(1), map.cell_center(GridPos::new(6, 17)));
    world.entity_mut(first).insert((
        WorkerTask::ToDropoff {
            source: ResourceId(1),
            dropoff: BuildingId(2),
            slot: GridPos::new(6, 17),
        },
        Carry::Holding {
            kind: ResourceKind::Food,
            amount: NonZeroU32::new(10).unwrap(),
        },
        GatherProgress::default(),
    ));

    step_economy(&mut world, &mut map, SIM_STEP_SECONDS);

    match world.get::<WorkerTask>(first).unwrap() {
        WorkerTask::ToSource { source, .. } => {
            assert_eq!(
                *source,
                ResourceId(1),
                "the worker routes back to its source"
            )
        }
        other => panic!("expected ToSource, got {other:?}"),
    }
    assert_eq!(world.get::<Carry>(first), Some(&Carry::Empty));
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile.food,
        210,
        "the deposit banks the carried food"
    );

    // A second worker delivering from the same node gets the same
    // return leg — finite sources share, they do not reserve.
    let second = spawn_worker(&mut world, UnitId(2), map.cell_center(GridPos::new(6, 17)));
    world.entity_mut(second).insert((
        WorkerTask::ToDropoff {
            source: ResourceId(1),
            dropoff: BuildingId(2),
            slot: GridPos::new(6, 17),
        },
        Carry::Holding {
            kind: ResourceKind::Food,
            amount: NonZeroU32::new(10).unwrap(),
        },
        GatherProgress::default(),
    ));

    step_economy(&mut world, &mut map, SIM_STEP_SECONDS);

    match world.get::<WorkerTask>(second).unwrap() {
        WorkerTask::ToSource { source, .. } => {
            assert_eq!(*source, ResourceId(1), "the second worker returns too")
        }
        other => panic!("expected ToSource, got {other:?}"),
    }
    assert_eq!(world.get::<Carry>(second), Some(&Carry::Empty));
}

#[test]
fn vanished_source_idles_empty_workers_and_routes_full_ones_to_the_dropoff() {
    let (mut world, mut map) = skirmish_world();

    let source_entity = world
        .resource::<ResourceIndex>()
        .entity(ResourceId(1))
        .expect("the fixture's ration cache");
    // Read the live footprint before despawning: the unblocked cells and
    // the gatherers' parked spots both derive from the source's real
    // anchor, never a duplicated coordinate.
    let source_footprint = *world.get::<Footprint>(source_entity).unwrap();
    let source_cell = source_footprint.anchor;
    let empty = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    let full = world.resource::<UnitIndex>().entity(UnitId(2)).unwrap();
    world.entity_mut(empty).insert(SimPosition::new(
        map.cell_center(GridPos::new(source_cell.x - 37, source_cell.y)),
    ));
    world.entity_mut(empty).insert((
        WorkerTask::Gathering {
            source: ResourceId(1),
        },
        Carry::Empty,
        GatherProgress::default(),
    ));
    world.entity_mut(full).insert(SimPosition::new(
        map.cell_center(GridPos::new(source_cell.x - 37, source_cell.y - 1)),
    ));
    world.entity_mut(full).insert((
        WorkerTask::Gathering {
            source: ResourceId(1),
        },
        Carry::Holding {
            kind: ResourceKind::Food,
            amount: NonZeroU32::new(10).unwrap(),
        },
        GatherProgress::default(),
    ));

    // The source depletes away under both gatherers.
    world.resource_mut::<ResourceIndex>().remove(ResourceId(1));
    for cell in source_footprint.cells() {
        map.set_blocked(cell, false);
    }
    world.despawn(source_entity);

    step_economy(&mut world, &mut map, SIM_STEP_SECONDS);

    assert_eq!(
        world.get::<WorkerTask>(empty),
        Some(&WorkerTask::Idle),
        "an empty-handed worker whose source vanished simply idles"
    );
    match world.get::<WorkerTask>(full).unwrap() {
        WorkerTask::ToDropoff { source, .. } => {
            assert_eq!(
                *source,
                ResourceId(1),
                "the full worker delivers what he holds"
            )
        }
        other => panic!("expected ToDropoff, got {other:?}"),
    }
    assert_eq!(
        world.get::<Carry>(full),
        Some(&Carry::Holding {
            kind: ResourceKind::Food,
            amount: NonZeroU32::new(10).unwrap(),
        }),
        "partial progress is not banked but the carry is kept"
    );
    let state = &world.resource::<TeamEconomy>().0[&TeamId(1)];
    assert_eq!(state.stockpile.food, 200, "nothing deposits before arrival");
}

#[test]
fn cancel_unit_activity_drops_combat_orders_and_preserves_carry() {
    let mut world = World::new();
    let map = GridMap::new(24, 24);
    let worker = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(4.5, 4.5),
        UnitKind::Worker,
        6.0,
    );
    world.entity_mut(worker).insert((
        Carry::Holding {
            kind: ResourceKind::Scrap,
            amount: NonZeroU32::new(5).unwrap(),
        },
        GatherProgress(0.5),
        WorkerTask::Gathering {
            source: ResourceId(1),
        },
        CombatOrder::AttackMove {
            destination: GridPos::new(9, 9),
            target: None,
            last_target_cell: None,
        },
        MoveOrder {
            waypoints: vec![map.cell_center(GridPos::new(5, 4))],
            next: 0,
            goal: GridPos::new(5, 4),
            map_revision: map.revision(),
            last_failed_replan: None,
            confine: None,
        },
    ));

    cancel_unit_activity(&mut world, worker);

    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    assert_eq!(
        world.get::<GatherProgress>(worker),
        Some(&GatherProgress(0.0))
    );
    assert!(world.get::<MoveOrder>(worker).is_none());
    assert!(world.get::<CombatOrder>(worker).is_none());
    // Carry is never touched.
    assert_eq!(
        world.get::<Carry>(worker),
        Some(&Carry::Holding {
            kind: ResourceKind::Scrap,
            amount: NonZeroU32::new(5).unwrap(),
        })
    );
}

/// Review item: a gatherer pushed away from its source (e.g. teleported by
/// a later building placement) must walk back instead of gathering from up
/// to seven cells away; nothing transfers while it is away.
#[test]
fn displaced_gatherer_walks_back_instead_of_gathering_from_afar() {
    let (mut world, mut map) = skirmish_world();
    let worker = world
        .resource::<UnitIndex>()
        .entity(UnitId(1))
        .expect("seeded worker");

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(TeamId(1), vec![UnitId(1)], ResourceId(1)),
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    for _ in 0..600 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
        if matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::Gathering { .. })
        ) {
            break;
        }
    }
    assert!(
        matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::Gathering {
                source: ResourceId(1)
            })
        ),
        "premise: the worker reached Gathering"
    );

    // Teleport it far off the source's perimeter — the offset keeps the
    // same displacement if the authored ration cache moves.
    let ration_cell = RESOURCES
        .iter()
        .find(|spawn| spawn.id == ResourceId(1))
        .expect("the authored ration cache")
        .cell;
    let away = map.cell_center(GridPos::new(ration_cell.x - 28, ration_cell.y + 6));
    world.entity_mut(worker).insert(SimPosition::new(away));
    step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        matches!(
            world.get::<WorkerTask>(worker),
            Some(WorkerTask::ToSource {
                source: ResourceId(1),
                ..
            })
        ),
        "a non-adjacent gatherer must be walking back, not gathering: {:?}",
        world.get::<WorkerTask>(worker)
    );
    assert_eq!(
        world.get::<Carry>(worker),
        Some(&Carry::Empty),
        "nothing transfers while away from the source"
    );
    assert!(
        world.get::<MoveOrder>(worker).is_some(),
        "the walk back installs a real route"
    );

    // The loop still completes: it walks back and gathers again.
    for _ in 0..600 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
        if world
            .get::<Carry>(worker)
            .map_or(0, |carry| carry.amount_or_zero())
            > 0
        {
            break;
        }
    }
    assert!(
        matches!(world.get::<Carry>(worker), Some(Carry::Holding { .. })),
        "the gatherer resumes gathering after walking back"
    );
}

/// Fog privacy at the gather reservation seam: a hidden enemy standing on a
/// source's only free approach cell must not surface as a gather reject —
/// hidden units reserve nothing, the worker is assigned that slot and the
/// collision resolves physically on arrival. Making the enemy visible flips
/// the outcome, proving the filter (not the map) decided it.
#[test]
fn hidden_units_do_not_reserve_gather_approach_cells() {
    let (mut world, mut map) = skirmish_world();
    reveal(&mut world, &map);

    // The rightmost standalone source: far from Team 1's home vision.
    let (source, entity) = world
        .resource::<ResourceIndex>()
        .iter()
        .filter(|(_, entity)| world.get::<Building>(**entity).is_none())
        .max_by_key(|(_, entity)| {
            let footprint = world.get::<Footprint>(**entity).unwrap();
            footprint.center().x as i32
        })
        .map(|(id, entity)| (*id, *entity))
        .unwrap();
    let footprint = *world.get::<Footprint>(entity).unwrap();

    // Wall the whole perimeter except its leftmost cell: exactly one
    // approach slot survives, and it is the one the hidden enemy takes.
    let free = footprint
        .perimeter_cells()
        .into_iter()
        .filter(|cell| map.is_walkable(*cell))
        .min_by_key(|cell| cell.x)
        .unwrap();
    for cell in footprint.perimeter_cells() {
        if cell != free {
            map.set_blocked(cell, true);
        }
    }

    // Explore the source with a scout, then send it home: the ground stays
    // explored but the approach cell leaves current vision.
    let scout = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    world.entity_mut(scout).insert(SimPosition::new(
        map.cell_center(GridPos::new(free.x - 5, free.y)),
    ));
    refresh_visibility(&mut world, &map);
    assert!(explored_by(&world, TeamId(1), footprint));
    // "Home" keeps its authored displacement west of the city anchor so
    // the fog geometry stays comparable on any map size.
    world.entity_mut(scout).insert(SimPosition::new(
        map.cell_center(GridPos::new(core_anchor().x - 42, core_anchor().y - 2)),
    ));
    refresh_visibility(&mut world, &map);
    assert!(!visible_to(&world, TeamId(1), free));

    // A hidden enemy worker parks on the only approach cell.
    let enemy = spawn_worker(&mut world, UnitId(80), map.cell_center(free));
    world.entity_mut(enemy).insert(Unit {
        id: UnitId(80),
        team: TeamId(2),
        kind: UnitKind::Worker,
        speed: 6.0,
    });
    refresh_visibility(&mut world, &map);
    assert!(!visible_to(&world, TeamId(1), free));

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(TeamId(1), vec![UnitId(1)], source),
    );
    assert_eq!(
        outcome.accepted_units,
        vec![UnitId(1)],
        "a hidden occupant never reserves the gather approach cell"
    );
    assert!(matches!(
        world.get::<WorkerTask>(scout),
        Some(WorkerTask::ToSource { slot, .. }) if *slot == free
    ));

    // Control: once the approach cell is on camera the enemy reserves it,
    // so a second worker's gather rejects.
    world.entity_mut(scout).insert(SimPosition::new(
        map.cell_center(GridPos::new(free.x - 5, free.y)),
    ));
    refresh_visibility(&mut world, &map);
    assert!(visible_to(&world, TeamId(1), free));
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        gather_command(TeamId(1), vec![UnitId(2)], source),
    );
    assert_eq!(
        outcome.rejected_units,
        vec![(UnitId(2), RejectReason::Crowded)],
        "a visible occupant still reserves the approach cell"
    );
}

/// Cold surface efficiency never touches the gather loop: the proven
/// ten-ticks-per-food contract holds unchanged with a freezing HeatState.
#[test]
fn cold_surface_efficiency_does_not_slow_gathering() {
    let (mut world, mut map) = skirmish_world();

    // Park the worker beside the authored ration cache and task it directly.
    let food_cell = RESOURCES
        .iter()
        .find(|spawn| spawn.id == ResourceId(1))
        .expect("the authored ration cache")
        .cell;
    let slot = GridPos::new(food_cell.x - 1, food_cell.y);
    let worker = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    world.entity_mut(worker).insert((
        SimPosition::new(map.cell_center(slot)),
        WorkerTask::ToSource {
            source: ResourceId(1),
            slot,
        },
    ));
    world.insert_resource(HeatState {
        supply: 0,
        demand: 4,
        ..HeatState::default()
    });

    // Arrival tick plus the ten gather ticks that bank one whole food warm.
    for _ in 0..11 {
        step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
    }

    assert_eq!(
        world.get::<Carry>(worker),
        Some(&Carry::Holding {
            kind: ResourceKind::Food,
            amount: NonZeroU32::new(1).unwrap()
        }),
        "cold must leave the gather cadence at real time"
    );
}

/// Spawns a completed Team-1 Depot at `anchor`, blocking its footprint — the
/// drop-off target for the automatic-return tests.
fn return_depot(world: &mut World, map: &mut GridMap, id: BuildingId, anchor: GridPos) -> Entity {
    let entity = world
        .spawn((
            Building {
                id,
                team: TeamId(1),
                kind: crate::catalog::BuildingKind::Depot,
                construction: crate::buildings::ConstructionState {
                    progress_seconds: 0.0,
                    complete: true,
                },
            },
            Footprint::new(anchor, 2, 2),
            Dropoff { team: TeamId(1) },
        ))
        .id();
    for cell in Footprint::new(anchor, 2, 2).cells() {
        map.set_blocked(cell, true);
    }
    world
        .get_resource_or_insert_with(BuildingIndex::default)
        .insert(id, entity);
    entity
}

fn carrying(kind: ResourceKind, amount: u32) -> Carry {
    Carry::Holding {
        kind,
        amount: NonZeroU32::new(amount).unwrap(),
    }
}

/// Live source, empty-handed: the released builder walks to the original
/// source and reserves its current cell plus the new nonempty goal.
#[test]
fn return_to_a_live_source_walks_the_empty_handed_worker_back() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    test_economy(&mut world);

    let source = ResourceId(1);
    let source_entity = spawn_resource_source(
        &mut world,
        &mut map,
        source,
        ResourceKind::Food,
        GridPos::new(4, 16),
        40,
    );
    let worker = spawn_worker(&mut world, UnitId(1), Vec2::new(10.5, 10.5));
    let mut used = seed_assignment_reservations(&world, &map, TeamId(1), &[]);

    assert!(return_worker_to_source(
        &mut world, &map, worker, source, &mut used
    ));

    let WorkerTask::ToSource {
        source: assigned,
        slot,
    } = world.get::<WorkerTask>(worker).unwrap()
    else {
        panic!(
            "expected ToSource, got {:?}",
            world.get::<WorkerTask>(worker)
        );
    };
    assert_eq!(*assigned, source);
    let footprint = *world.get::<Footprint>(source_entity).unwrap();
    assert!(footprint.is_immediately_adjacent(*slot));
    assert_eq!(
        world.get::<MoveOrder>(worker).map(|order| order.goal),
        Some(*slot)
    );
    assert_eq!(used.get(&GridPos::new(10, 10)), Some(&1));
    assert_eq!(used.get(slot), Some(&1));
}

/// Live source while carrying: deposit at an own drop-off first, retaining the
/// original source id for the post-deposit return.
#[test]
fn return_to_a_live_source_deposits_carry_first() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    test_economy(&mut world);

    let source = ResourceId(1);
    spawn_resource_source(
        &mut world,
        &mut map,
        source,
        ResourceKind::Food,
        GridPos::new(4, 16),
        40,
    );
    return_depot(&mut world, &mut map, BuildingId(7), GridPos::new(16, 16));
    let worker = spawn_worker(&mut world, UnitId(1), Vec2::new(10.5, 10.5));
    world
        .entity_mut(worker)
        .insert(carrying(ResourceKind::Food, 5));
    let mut used = seed_assignment_reservations(&world, &map, TeamId(1), &[]);

    assert!(return_worker_to_source(
        &mut world, &map, worker, source, &mut used
    ));

    let WorkerTask::ToDropoff {
        source: assigned,
        dropoff,
        ..
    } = world.get::<WorkerTask>(worker).unwrap()
    else {
        panic!(
            "expected ToDropoff, got {:?}",
            world.get::<WorkerTask>(worker)
        );
    };
    assert_eq!(*assigned, source);
    assert_eq!(*dropoff, BuildingId(7));
    assert_eq!(
        world.get::<Carry>(worker),
        Some(&carrying(ResourceKind::Food, 5)),
        "automatic return never discards Carry"
    );
}

/// Known-depleted source while carrying: deposit at an own drop-off with the
/// original depleted source id, so the existing post-deposit same-kind
/// fallback runs afterwards.
#[test]
fn return_after_depletion_deposits_before_the_same_kind_fallback() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    test_economy(&mut world);

    let depleted = ResourceId(1);
    let source_entity = spawn_resource_source(
        &mut world,
        &mut map,
        depleted,
        ResourceKind::Food,
        GridPos::new(4, 16),
        0,
    );
    for cell in world.get::<Footprint>(source_entity).unwrap().cells() {
        map.set_blocked(cell, false);
    }
    world.despawn(source_entity);
    world
        .resource_mut::<ResourceIndex>()
        .remove_depleted(depleted, ResourceKind::Food);
    spawn_resource_source(
        &mut world,
        &mut map,
        ResourceId(2),
        ResourceKind::Food,
        GridPos::new(20, 20),
        40,
    );
    return_depot(&mut world, &mut map, BuildingId(7), GridPos::new(16, 16));
    let worker = spawn_worker(&mut world, UnitId(1), Vec2::new(10.5, 10.5));
    world
        .entity_mut(worker)
        .insert(carrying(ResourceKind::Food, 5));
    let mut used = seed_assignment_reservations(&world, &map, TeamId(1), &[]);

    assert!(return_worker_to_source(
        &mut world, &map, worker, depleted, &mut used
    ));

    let WorkerTask::ToDropoff {
        source: assigned,
        dropoff,
        ..
    } = world.get::<WorkerTask>(worker).unwrap()
    else {
        panic!(
            "expected ToDropoff, got {:?}",
            world.get::<WorkerTask>(worker)
        );
    };
    assert_eq!(*assigned, depleted, "the depleted source id is retained");
    assert_eq!(*dropoff, BuildingId(7));
}

/// Known-depleted source while empty-handed: use the existing nearest
/// explored same-kind source selection, with a stable `ResourceId` tie-break.
#[test]
fn return_after_depletion_picks_the_nearest_explored_same_kind_source() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    test_economy(&mut world);

    let depleted = ResourceId(1);
    let source_entity = spawn_resource_source(
        &mut world,
        &mut map,
        depleted,
        ResourceKind::Food,
        GridPos::new(10, 2),
        0,
    );
    for cell in world.get::<Footprint>(source_entity).unwrap().cells() {
        map.set_blocked(cell, false);
    }
    world.despawn(source_entity);
    world
        .resource_mut::<ResourceIndex>()
        .remove_depleted(depleted, ResourceKind::Food);
    // Two same-kind sources exactly equidistant from the worker: the lower
    // ResourceId must win regardless of index iteration order.
    spawn_resource_source(
        &mut world,
        &mut map,
        ResourceId(3),
        ResourceKind::Food,
        GridPos::new(16, 16),
        40,
    );
    spawn_resource_source(
        &mut world,
        &mut map,
        ResourceId(2),
        ResourceKind::Food,
        GridPos::new(4, 4),
        40,
    );
    let worker = spawn_worker(&mut world, UnitId(1), Vec2::new(10.5, 10.5));
    let mut used = seed_assignment_reservations(&world, &map, TeamId(1), &[]);

    assert!(return_worker_to_source(
        &mut world, &map, worker, depleted, &mut used
    ));

    let WorkerTask::ToSource {
        source: assigned, ..
    } = world.get::<WorkerTask>(worker).unwrap()
    else {
        panic!(
            "expected ToSource, got {:?}",
            world.get::<WorkerTask>(worker)
        );
    };
    assert_eq!(
        *assigned,
        ResourceId(2),
        "the lower ResourceId wins an exact distance tie"
    );
}

/// A missing source with no depletion record fails silently even when a
/// drop-off is available: the released worker stays Idle, its Carry survives,
/// no route feedback is recorded, and its own reservations are restored.
#[test]
fn failed_return_idles_without_carry_loss_or_feedback() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    test_economy(&mut world);
    return_depot(&mut world, &mut map, BuildingId(7), GridPos::new(16, 16));

    let worker = spawn_worker(&mut world, UnitId(1), Vec2::new(10.5, 10.5));
    world
        .entity_mut(worker)
        .insert(carrying(ResourceKind::Food, 5));
    let mut used = seed_assignment_reservations(&world, &map, TeamId(1), &[]);

    assert!(!return_worker_to_source(
        &mut world,
        &map,
        worker,
        ResourceId(9_999),
        &mut used
    ));

    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    assert!(world.get::<MoveOrder>(worker).is_none());
    assert_eq!(
        world.get::<Carry>(worker),
        Some(&carrying(ResourceKind::Food, 5)),
        "a failed return never discards Carry"
    );
    assert_eq!(used.get(&GridPos::new(10, 10)), Some(&1));
    assert!(
        world.get_resource::<LastRouteReject>().is_none(),
        "automatic return failures never surface as route feedback"
    );
}

/// Live source, carrying, but no reachable drop-off: fail with Carry intact,
/// Idle, and no typed feedback.
#[test]
fn return_without_a_reachable_dropoff_idles_silently() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    test_economy(&mut world);

    let source = ResourceId(1);
    spawn_resource_source(
        &mut world,
        &mut map,
        source,
        ResourceKind::Food,
        GridPos::new(4, 16),
        40,
    );
    let worker = spawn_worker(&mut world, UnitId(1), Vec2::new(10.5, 10.5));
    world
        .entity_mut(worker)
        .insert(carrying(ResourceKind::Food, 5));
    let mut used = seed_assignment_reservations(&world, &map, TeamId(1), &[]);

    assert!(!return_worker_to_source(
        &mut world, &map, worker, source, &mut used
    ));

    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    assert_eq!(
        world.get::<Carry>(worker),
        Some(&carrying(ResourceKind::Food, 5))
    );
    assert!(world.get_resource::<LastRouteReject>().is_none());
}

/// Two released workers competing for the same source get distinct slots from
/// one shared reservation map.
#[test]
fn competing_returns_take_distinct_source_slots() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    test_economy(&mut world);

    let source = ResourceId(1);
    spawn_resource_source(
        &mut world,
        &mut map,
        source,
        ResourceKind::Food,
        GridPos::new(10, 16),
        40,
    );
    let first = spawn_worker(&mut world, UnitId(1), Vec2::new(8.5, 10.5));
    let second = spawn_worker(&mut world, UnitId(2), Vec2::new(12.5, 10.5));
    let mut used = seed_assignment_reservations(&world, &map, TeamId(1), &[]);

    assert!(return_worker_to_source(
        &mut world, &map, first, source, &mut used
    ));
    assert!(return_worker_to_source(
        &mut world, &map, second, source, &mut used
    ));

    let slot_of = |worker| match world.get::<WorkerTask>(worker).unwrap() {
        WorkerTask::ToSource { slot, .. } => *slot,
        task => panic!("expected ToSource, got {task:?}"),
    };
    let (first_slot, second_slot) = (slot_of(first), slot_of(second));
    assert_ne!(first_slot, second_slot);
    assert_eq!(used.get(&first_slot), Some(&1));
    assert_eq!(used.get(&second_slot), Some(&1));
}

/// Automatic return trusts the caller's fog-aware reservations: a hidden enemy
/// on the source's only free approach cell never blocks the released builder,
/// while the same cell reserves once it is on camera.
#[test]
fn automatic_return_ignores_hidden_foreign_occupancy() {
    let (mut world, mut map) = skirmish_world();
    reveal(&mut world, &map);

    let (source, entity) = world
        .resource::<ResourceIndex>()
        .iter()
        .filter(|(_, entity)| world.get::<Building>(**entity).is_none())
        .max_by_key(|(_, entity)| {
            let footprint = world.get::<Footprint>(**entity).unwrap();
            footprint.center().x as i32
        })
        .map(|(id, entity)| (*id, *entity))
        .unwrap();
    let footprint = *world.get::<Footprint>(entity).unwrap();
    let free = footprint
        .perimeter_cells()
        .into_iter()
        .filter(|cell| map.is_walkable(*cell))
        .min_by_key(|cell| cell.x)
        .unwrap();
    for cell in footprint.perimeter_cells() {
        if cell != free {
            map.set_blocked(cell, true);
        }
    }

    // Explore the source, then leave: its ground stays explored while the
    // approach cell leaves current vision.
    let scout = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    world.entity_mut(scout).insert(SimPosition::new(
        map.cell_center(GridPos::new(free.x - 5, free.y)),
    ));
    refresh_visibility(&mut world, &map);
    assert!(explored_by(&world, TeamId(1), footprint));
    // "Home" keeps its authored displacement west of the city anchor so
    // the fog geometry stays comparable on any map size.
    world.entity_mut(scout).insert(SimPosition::new(
        map.cell_center(GridPos::new(core_anchor().x - 42, core_anchor().y - 2)),
    ));
    refresh_visibility(&mut world, &map);
    assert!(!visible_to(&world, TeamId(1), free));

    let enemy = spawn_worker(&mut world, UnitId(80), map.cell_center(free));
    world.entity_mut(enemy).insert(Unit {
        id: UnitId(80),
        team: TeamId(2),
        kind: UnitKind::Worker,
        speed: 6.0,
    });
    refresh_visibility(&mut world, &map);
    assert!(!visible_to(&world, TeamId(1), free));

    // The released worker keeps its own authored displacement east of the
    // scout's home cell so its return route stays comparable on any map
    // size.
    let released = spawn_worker(
        &mut world,
        UnitId(90),
        map.cell_center(GridPos::new(core_anchor().x - 32, core_anchor().y - 2)),
    );
    let mut used = seed_assignment_reservations(&world, &map, TeamId(1), &[]);
    assert!(!used.contains_key(&free));
    assert!(return_worker_to_source(
        &mut world, &map, released, source, &mut used
    ));
    assert!(
        matches!(
            world.get::<WorkerTask>(released),
            Some(WorkerTask::ToSource { slot, .. }) if *slot == free
        ),
        "a hidden occupant never reserves the automatic return slot"
    );
}

/// Wave entries can land in different disconnected components. The memo keeps
/// each exhausted component instead of overwriting the previous one, so
/// alternating starts do not re-flood the map.
#[test]
fn slot_picker_memoizes_disconnected_components_independently() {
    let mut map = GridMap::new(16, 16);
    for y in 0..16 {
        map.set_blocked(GridPos::new(5, y), true);
    }
    for y in 9..=11 {
        for x in 9..=11 {
            if x == 10 && y == 10 {
                continue;
            }
            map.set_blocked(GridPos::new(x, y), true);
        }
    }
    let goal = [GridPos::new(10, 10)];
    let mut memo = ReachabilityCache::default();

    let calls = map.path_call_count();
    assert_eq!(
        pick_reachable_slot_memoized(&map, TeamId(1), GridPos::new(1, 1), &goal, &mut memo),
        Err(RejectReason::Unreachable)
    );
    assert_eq!(map.path_call_count() - calls, 2, "left component fill");

    let calls = map.path_call_count();
    assert_eq!(
        pick_reachable_slot_memoized(&map, TeamId(1), GridPos::new(6, 1), &goal, &mut memo),
        Err(RejectReason::Unreachable)
    );
    assert_eq!(map.path_call_count() - calls, 2, "right component fill");

    for start in [GridPos::new(2, 2), GridPos::new(7, 2)] {
        let calls = map.path_call_count();
        assert_eq!(
            pick_reachable_slot_memoized(&map, TeamId(1), start, &goal, &mut memo),
            Err(RejectReason::Unreachable)
        );
        assert_eq!(
            map.path_call_count() - calls,
            0,
            "{start:?} must hit its retained component memo"
        );
    }
}

/// A one-shot pick cannot reuse a memo, so a single unreachable goal costs only
/// its targeted search. The memo-bearing batch pays one exhausted flood and
/// answers later starts in the same component from it.
#[test]
fn one_shot_pick_skips_the_cache_fill_flood_for_a_single_unreachable_goal() {
    let mut map = GridMap::new(16, 16);
    // Seal the 3x3 ring around (10,10); it is the only candidate.
    for y in 9..=11 {
        for x in 9..=11 {
            if x == 10 && y == 10 {
                continue;
            }
            map.set_blocked(GridPos::new(x, y), true);
        }
    }
    let goal = [GridPos::new(10, 10)];
    assert!(map.is_walkable(goal[0]));

    let calls = map.path_call_count();
    let one_shot = pick_reachable_slot(&map, TeamId(1), GridPos::new(1, 1), &goal);
    assert_eq!(one_shot, Err(RejectReason::Unreachable));
    assert_eq!(
        map.path_call_count() - calls,
        1,
        "a one-shot miss runs the targeted A* and no cache-fill flood"
    );

    let mut memo = ReachabilityCache::default();
    let calls = map.path_call_count();
    let batch = pick_reachable_slot_memoized(&map, TeamId(1), GridPos::new(1, 1), &goal, &mut memo);
    assert_eq!(batch, Err(RejectReason::Unreachable));
    assert_eq!(
        map.path_call_count() - calls,
        2,
        "the batch miss fills the exhausted component"
    );

    let calls = map.path_call_count();
    let later = pick_reachable_slot_memoized(&map, TeamId(1), GridPos::new(2, 2), &goal, &mut memo);
    assert_eq!(later, Err(RejectReason::Unreachable));
    assert_eq!(
        map.path_call_count() - calls,
        0,
        "another start in the component answers from the memo"
    );
}

/// The post-deposit and builder-return wrapper (`route_back_to_source`) pays
/// one targeted search for a source whose only legal slot is unreachable; it
/// does not fill a memo it cannot reuse.
#[test]
fn source_return_wrapper_skips_the_cache_fill_flood() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    test_economy(&mut world);
    spawn_resource_source(
        &mut world,
        &mut map,
        ResourceId(1),
        ResourceKind::Food,
        GridPos::new(10, 10),
        400,
    );
    // Keep only the perimeter cell (11,10) walkable, then isolate it from the
    // outside at (12,10).
    for y in 9..=11 {
        for x in 9..=11 {
            let cell = GridPos::new(x, y);
            if cell == GridPos::new(10, 10) || cell == GridPos::new(11, 10) {
                continue;
            }
            map.set_blocked(cell, true);
        }
    }
    map.set_blocked(GridPos::new(12, 10), true);
    assert!(map.is_walkable(GridPos::new(11, 10)));
    let worker = spawn_worker(&mut world, UnitId(1), map.cell_center(GridPos::new(2, 2)));

    let calls = map.path_call_count();
    let result = route_back_to_source(&world, &map, worker, ResourceId(1));
    assert_eq!(result, Err(RejectReason::Unreachable));
    assert_eq!(
        map.path_call_count() - calls,
        1,
        "the return wrapper runs one targeted search, not the cache-fill flood"
    );
    assert_eq!(
        world.get::<WorkerTask>(worker),
        Some(&WorkerTask::Idle),
        "routing mutates nothing; the caller keeps its cleanup policy"
    );
}

// ---- Crowded deposits move on --------------------------------------------

/// Occupies every immediate-perimeter cell of a 1x1 source with idle workers.
fn fill_source_perimeter(world: &mut World, map: &GridMap, cell: GridPos, next_unit_id: &mut u32) {
    for slot in Footprint::new(cell, 1, 1).perimeter_cells() {
        if map.is_walkable(slot) {
            spawn_worker(world, UnitId(*next_unit_id), map.cell_center(slot));
            *next_unit_id += 1;
        }
    }
}

#[test]
fn crowded_deposit_after_dropoff_and_displacement_moves_worker_to_nearest_open_same_kind() {
    let mut world = World::new();
    let mut map = GridMap::new(32, 32);
    test_economy(&mut world);
    let dropoff = BuildingId(1);
    return_depot(&mut world, &mut map, dropoff, GridPos::new(10, 10));
    let crowded_cell = GridPos::new(4, 10);
    let crowded = ResourceId(1);
    let near_open = ResourceId(2);
    let far_open = ResourceId(3);
    spawn_resource_source(
        &mut world,
        &mut map,
        crowded,
        ResourceKind::Food,
        crowded_cell,
        500,
    );
    spawn_resource_source(
        &mut world,
        &mut map,
        near_open,
        ResourceKind::Food,
        GridPos::new(16, 10),
        500,
    );
    spawn_resource_source(
        &mut world,
        &mut map,
        far_open,
        ResourceKind::Food,
        GridPos::new(26, 10),
        500,
    );
    let mut next_id = 10;
    fill_source_perimeter(&mut world, &map, crowded_cell, &mut next_id);

    // Case 1: deposit arrival when original live source is full.
    let worker = spawn_worker(&mut world, UnitId(1), map.cell_center(GridPos::new(9, 10)));
    world.entity_mut(worker).insert((
        WorkerTask::ToDropoff {
            source: crowded,
            dropoff,
            slot: GridPos::new(9, 10),
        },
        carrying(ResourceKind::Food, 10),
    ));
    let food_before = world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile.food;
    step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile.food,
        food_before + 10
    );
    match world.get::<WorkerTask>(worker) {
        Some(WorkerTask::ToSource { source, .. }) => assert_eq!(*source, near_open),
        other => panic!("expected move-on to nearest open deposit, got {other:?}"),
    }
    assert!(world.get_resource::<LastRouteReject>().is_none());

    // Case 2: pushed off cell while gathering at a crowded source.
    let displaced = spawn_worker(&mut world, UnitId(2), map.cell_center(GridPos::new(12, 12)));
    world.entity_mut(displaced).insert((
        WorkerTask::Gathering { source: crowded },
        Carry::Empty,
        GatherProgress(0.5),
    ));
    step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
    match world.get::<WorkerTask>(displaced) {
        Some(WorkerTask::ToSource { source, .. }) => assert_eq!(*source, near_open),
        other => panic!("expected displaced worker to move on, got {other:?}"),
    }
    assert!(world.get_resource::<LastRouteReject>().is_none());
}

#[test]
fn two_builders_released_from_crowded_live_source_pick_distinct_next_slots() {
    let mut world = World::new();
    let mut map = GridMap::new(32, 32);
    test_economy(&mut world);
    let crowded_cell = GridPos::new(4, 10);
    let crowded = ResourceId(1);
    let alt = ResourceId(2);
    spawn_resource_source(
        &mut world,
        &mut map,
        crowded,
        ResourceKind::Scrap,
        crowded_cell,
        500,
    );
    spawn_resource_source(
        &mut world,
        &mut map,
        alt,
        ResourceKind::Scrap,
        GridPos::new(16, 10),
        500,
    );
    let mut next_id = 10;
    fill_source_perimeter(&mut world, &map, crowded_cell, &mut next_id);

    let first = spawn_worker(&mut world, UnitId(1), map.cell_center(GridPos::new(10, 10)));
    let second = spawn_worker(&mut world, UnitId(2), map.cell_center(GridPos::new(10, 11)));
    let mut used = seed_assignment_reservations(&world, &map, TeamId(1), &[]);

    assert!(return_worker_to_source(
        &mut world, &map, first, crowded, &mut used
    ));
    assert!(return_worker_to_source(
        &mut world, &map, second, crowded, &mut used
    ));

    let (source_a, slot_a) = match world.get::<WorkerTask>(first).unwrap() {
        WorkerTask::ToSource { source, slot } => (*source, *slot),
        other => panic!("expected ToSource for first, got {other:?}"),
    };
    let (source_b, slot_b) = match world.get::<WorkerTask>(second).unwrap() {
        WorkerTask::ToSource { source, slot } => (*source, *slot),
        other => panic!("expected ToSource for second, got {other:?}"),
    };
    assert_eq!(source_a, alt);
    assert_eq!(source_b, alt);
    assert_ne!(slot_a, slot_b, "shared batch reservations prevent overlap");
}

#[test]
fn all_deposits_full_idles_silently_without_route_reject() {
    let mut world = World::new();
    let mut map = GridMap::new(32, 32);
    test_economy(&mut world);
    let dropoff = BuildingId(1);
    return_depot(&mut world, &mut map, dropoff, GridPos::new(10, 10));
    let cell_a = GridPos::new(4, 10);
    let cell_b = GridPos::new(20, 10);
    let src_a = ResourceId(1);
    spawn_resource_source(&mut world, &mut map, src_a, ResourceKind::Coal, cell_a, 500);
    spawn_resource_source(
        &mut world,
        &mut map,
        ResourceId(2),
        ResourceKind::Coal,
        cell_b,
        500,
    );
    let mut next_id = 10;
    fill_source_perimeter(&mut world, &map, cell_a, &mut next_id);
    fill_source_perimeter(&mut world, &map, cell_b, &mut next_id);

    let worker = spawn_worker(&mut world, UnitId(1), map.cell_center(GridPos::new(9, 10)));
    world.entity_mut(worker).insert((
        WorkerTask::ToDropoff {
            source: src_a,
            dropoff,
            slot: GridPos::new(9, 10),
        },
        carrying(ResourceKind::Coal, 10),
    ));
    step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    assert!(
        world.get_resource::<LastRouteReject>().is_none(),
        "all deposits full must idle silently"
    );
}

#[test]
fn last_load_from_depleted_deposit_distinguishes_full_vs_cut_off_second_deposit() {
    // Subcase A: B is full -> load credited, idle silently, no LastRouteReject.
    {
        let mut world = World::new();
        let mut map = GridMap::new(32, 32);
        test_economy(&mut world);
        let dropoff = BuildingId(1);
        return_depot(&mut world, &mut map, dropoff, GridPos::new(10, 10));
        let src_a = ResourceId(1);
        let a_entity = spawn_resource_source(
            &mut world,
            &mut map,
            src_a,
            ResourceKind::Scrap,
            GridPos::new(4, 10),
            1,
        );
        deplete_source(&mut world, &mut map, a_entity);
        let cell_b = GridPos::new(20, 10);
        spawn_resource_source(
            &mut world,
            &mut map,
            ResourceId(2),
            ResourceKind::Scrap,
            cell_b,
            500,
        );
        let mut next_id = 10;
        fill_source_perimeter(&mut world, &map, cell_b, &mut next_id);

        let worker = spawn_worker(&mut world, UnitId(1), map.cell_center(GridPos::new(9, 10)));
        world.entity_mut(worker).insert((
            WorkerTask::ToDropoff {
                source: src_a,
                dropoff,
                slot: GridPos::new(9, 10),
            },
            carrying(ResourceKind::Scrap, 7),
        ));
        let scrap_before = world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap;
        step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
        assert_eq!(
            world.resource::<TeamEconomy>().0[&TeamId(1)]
                .stockpile
                .scrap,
            scrap_before + 7
        );
        assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
        assert!(
            world.get_resource::<LastRouteReject>().is_none(),
            "full second deposit after depletion must idle silently"
        );
    }

    // Subcase B: B has free slots but is walled off -> load credited, LastRouteReject::Unreachable.
    {
        let mut world = World::new();
        let mut map = GridMap::new(32, 32);
        test_economy(&mut world);
        let dropoff = BuildingId(1);
        return_depot(&mut world, &mut map, dropoff, GridPos::new(10, 10));
        let src_a = ResourceId(1);
        let a_entity = spawn_resource_source(
            &mut world,
            &mut map,
            src_a,
            ResourceKind::Scrap,
            GridPos::new(4, 10),
            1,
        );
        deplete_source(&mut world, &mut map, a_entity);
        let cell_b = GridPos::new(20, 10);
        spawn_resource_source(
            &mut world,
            &mut map,
            ResourceId(2),
            ResourceKind::Scrap,
            cell_b,
            500,
        );
        // Wall off B at radius 2 so perimeter cells stay free/walkable but unreachable.
        for x in 18..=22 {
            map.set_blocked(GridPos::new(x, 8), true);
            map.set_blocked(GridPos::new(x, 12), true);
        }
        for y in 8..=12 {
            map.set_blocked(GridPos::new(18, y), true);
            map.set_blocked(GridPos::new(22, y), true);
        }

        let worker = spawn_worker(&mut world, UnitId(1), map.cell_center(GridPos::new(9, 10)));
        world.entity_mut(worker).insert((
            WorkerTask::ToDropoff {
                source: src_a,
                dropoff,
                slot: GridPos::new(9, 10),
            },
            carrying(ResourceKind::Scrap, 7),
        ));
        let scrap_before = world.resource::<TeamEconomy>().0[&TeamId(1)]
            .stockpile
            .scrap;
        step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
        assert_eq!(
            world.resource::<TeamEconomy>().0[&TeamId(1)]
                .stockpile
                .scrap,
            scrap_before + 7
        );
        assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
        assert_eq!(
            world.resource::<LastRouteReject>().0.get(&TeamId(1)),
            Some(&RejectReason::Unreachable),
            "cut-off second deposit after depletion must keep the warning"
        );
    }
}

#[test]
fn cut_off_worker_without_full_alternative_still_reports_unreachable() {
    let mut world = World::new();
    let mut map = GridMap::new(32, 32);
    test_economy(&mut world);
    let dropoff = BuildingId(1);
    return_depot(&mut world, &mut map, dropoff, GridPos::new(10, 10));
    let src_a = ResourceId(1);
    let cell_a = GridPos::new(20, 10);
    spawn_resource_source(&mut world, &mut map, src_a, ResourceKind::Food, cell_a, 500);
    for x in 18..=22 {
        map.set_blocked(GridPos::new(x, 8), true);
        map.set_blocked(GridPos::new(x, 12), true);
    }
    for y in 8..=12 {
        map.set_blocked(GridPos::new(18, y), true);
        map.set_blocked(GridPos::new(22, y), true);
    }
    let worker = spawn_worker(&mut world, UnitId(1), map.cell_center(GridPos::new(9, 10)));
    world.entity_mut(worker).insert((
        WorkerTask::ToDropoff {
            source: src_a,
            dropoff,
            slot: GridPos::new(9, 10),
        },
        carrying(ResourceKind::Food, 5),
    ));
    step_economy(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    assert_eq!(
        world.resource::<LastRouteReject>().0.get(&TeamId(1)),
        Some(&RejectReason::Unreachable)
    );
}

#[test]
fn direct_gather_on_full_deposit_still_refuses_crowded() {
    let mut world = World::new();
    let mut map = GridMap::new(32, 32);
    test_economy(&mut world);
    let cell = GridPos::new(10, 10);
    let src = ResourceId(1);
    spawn_resource_source(&mut world, &mut map, src, ResourceKind::Food, cell, 500);
    let mut next_id = 10;
    fill_source_perimeter(&mut world, &map, cell, &mut next_id);
    let worker = spawn_worker(&mut world, UnitId(1), map.cell_center(GridPos::new(2, 2)));
    let result = apply_gather(&mut world, &mut map, TeamId(1), vec![UnitId(1)], src);
    assert_eq!(
        result.rejected_units,
        vec![(UnitId(1), RejectReason::Crowded)]
    );
    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
}

#[test]
fn blocked_source_perimeters_are_cut_off_not_crowded() {
    // Original source: every approach cell is blocked, so the empty candidate
    // list means cut off, not full.
    {
        let mut world = World::new();
        let mut map = GridMap::new(32, 32);
        test_economy(&mut world);
        let dropoff = BuildingId(1);
        return_depot(&mut world, &mut map, dropoff, GridPos::new(10, 10));
        let source = ResourceId(1);
        let cell = GridPos::new(20, 10);
        spawn_resource_source(&mut world, &mut map, source, ResourceKind::Food, cell, 500);
        for slot in Footprint::new(cell, 1, 1).perimeter_cells() {
            map.set_blocked(slot, true);
        }
        let worker = spawn_worker(&mut world, UnitId(1), map.cell_center(GridPos::new(9, 10)));
        world.entity_mut(worker).insert((
            WorkerTask::ToDropoff {
                source,
                dropoff,
                slot: GridPos::new(9, 10),
            },
            carrying(ResourceKind::Food, 5),
        ));

        step_economy(&mut world, &mut map, SIM_STEP_SECONDS);

        assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
        assert_eq!(
            world
                .get_resource::<LastRouteReject>()
                .and_then(|reject| reject.0.get(&TeamId(1))),
            Some(&RejectReason::Unreachable),
            "a physically blocked source perimeter is cut off, not crowded"
        );
    }

    // Alternative source: a depleted original sends the picker to B, but B's
    // blocked perimeter must not masquerade as a full one either.
    {
        let mut world = World::new();
        let mut map = GridMap::new(32, 32);
        test_economy(&mut world);
        let dropoff = BuildingId(1);
        return_depot(&mut world, &mut map, dropoff, GridPos::new(10, 10));
        let source_a = ResourceId(1);
        let a_entity = spawn_resource_source(
            &mut world,
            &mut map,
            source_a,
            ResourceKind::Scrap,
            GridPos::new(4, 10),
            1,
        );
        deplete_source(&mut world, &mut map, a_entity);
        let cell_b = GridPos::new(20, 10);
        spawn_resource_source(
            &mut world,
            &mut map,
            ResourceId(2),
            ResourceKind::Scrap,
            cell_b,
            500,
        );
        for slot in Footprint::new(cell_b, 1, 1).perimeter_cells() {
            map.set_blocked(slot, true);
        }
        let worker = spawn_worker(&mut world, UnitId(1), map.cell_center(GridPos::new(9, 10)));
        world.entity_mut(worker).insert((
            WorkerTask::ToDropoff {
                source: source_a,
                dropoff,
                slot: GridPos::new(9, 10),
            },
            carrying(ResourceKind::Scrap, 7),
        ));

        step_economy(&mut world, &mut map, SIM_STEP_SECONDS);

        assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
        assert_eq!(
            world
                .get_resource::<LastRouteReject>()
                .and_then(|reject| reject.0.get(&TeamId(1))),
            Some(&RejectReason::Unreachable),
            "a physically blocked alternative perimeter is cut off, not crowded"
        );
    }

    // Direct gather order: the same blocked ring must not read as a full
    // deposit to a worker ordered straight onto it.
    {
        let mut world = World::new();
        let mut map = GridMap::new(32, 32);
        test_economy(&mut world);
        let source = ResourceId(1);
        let cell = GridPos::new(20, 10);
        spawn_resource_source(&mut world, &mut map, source, ResourceKind::Food, cell, 500);
        for slot in Footprint::new(cell, 1, 1).perimeter_cells() {
            map.set_blocked(slot, true);
        }
        let worker = spawn_worker(&mut world, UnitId(1), map.cell_center(GridPos::new(9, 10)));

        let result = apply_gather(&mut world, &mut map, TeamId(1), vec![UnitId(1)], source);

        assert_eq!(
            result.rejected_units,
            vec![(UnitId(1), RejectReason::Unreachable)],
            "a physically blocked source perimeter is cut off, not crowded"
        );
        assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    }
}
