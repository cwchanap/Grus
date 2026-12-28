use std::collections::HashMap;

use bevy::prelude::{Entity, World};

use super::*;
use crate::buildings::{
    Building, BuildingIndex, spawn_completed_building, step_construction, step_worker_sweep,
};
use crate::catalog::{BuildingKind, UnitKind, unit_spec};
use crate::combat::{CombatTarget, Health, destroy_building, step_combat};
use crate::commands::{
    CommandResult, PlayerCommand, RejectReason, apply_player_command, spawn_unit,
};
use crate::economy::{ResourceStockpile, TeamEconomy};
use crate::fixture::{
    MAP_HEIGHT, MAP_WIDTH, MapFixture, clear_match_world, seed_survival, starting_city_area,
    starting_wall_gates, starting_wall_interior,
};
use crate::ids::{BuildingId, IdAllocator, TeamId, UnitId};
use crate::map::{Footprint, GridMap, GridPos};
use crate::movement::{SIM_STEP_SECONDS, step_movement};
use crate::session::{MatchPhase, MatchSession};

const TEAM: TeamId = TeamId(1);

fn survival_world() -> (World, GridMap) {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_survival(&mut world, &mut map, &fixture);
    (world, map)
}

fn team_scrap(world: &mut World, scrap: u32) {
    world
        .resource_mut::<TeamEconomy>()
        .0
        .get_mut(&TEAM)
        .unwrap()
        .stockpile
        .scrap = scrap;
}

fn stockpile_of(world: &World) -> ResourceStockpile {
    world.resource::<TeamEconomy>().0[&TEAM].stockpile
}

fn reinforce(world: &mut World, map: &mut GridMap, issuer: TeamId) -> CommandResult {
    apply_player_command(world, map, PlayerCommand::Reinforce { issuer })
}

fn buy_step(world: &mut World, map: &mut GridMap) -> CommandResult {
    let result = reinforce(world, map, TEAM);
    assert_eq!(result.reject, None, "step purchase rejected: {result:?}");
    result
}

fn health_of(world: &World, entity: Entity) -> (u32, u32) {
    let health = world.get::<Health>(entity).expect("building health");
    (health.current, health.max)
}

fn building_at_cell(world: &World, cell: GridPos) -> (BuildingId, Entity) {
    for (id, entity) in world.resource::<BuildingIndex>().iter() {
        if world
            .get::<Footprint>(*entity)
            .is_some_and(|footprint| footprint.anchor == cell)
        {
            return (*id, *entity);
        }
    }
    panic!("no building at {cell:?}");
}

/// The seeded Wall immediately east of a start Gate — derived from the
/// Gate's own table cell, never a copied coordinate.
fn wall_beside_first_gate() -> GridPos {
    let gate = starting_wall_gates()[0];
    GridPos::new(gate.x + 1, gate.y)
}

/// A walkable 1×1 interior cell whose whole perimeter stays interior ground.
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

/// A walkable cell well outside the walled city for a Team-2 bystander.
fn open_ground_outside_city(map: &GridMap) -> GridPos {
    let city = starting_city_area();
    for y in 0..MAP_HEIGHT {
        for x in 0..MAP_WIDTH {
            let cell = GridPos::new(x, y);
            if !city.contains(cell) && map.is_walkable(cell) {
                return cell;
            }
        }
    }
    panic!("no open ground outside the city");
}

/// Every live building's (team, kind, current, max), the before/after
/// baseline the rescale tests compare against.
fn building_census(world: &World) -> HashMap<BuildingId, (TeamId, BuildingKind, u32, u32)> {
    world
        .resource::<BuildingIndex>()
        .iter()
        .map(|(id, entity)| {
            let building = world.get::<Building>(*entity).expect("indexed building");
            let health = world.get::<Health>(*entity).expect("building health");
            (
                *id,
                (building.team, building.kind, health.current, health.max),
            )
        })
        .collect()
}

/// Team 1 Walls and Gates at `step`'s expected health; every other entry
/// byte-for-byte equal to `before`.
fn assert_only_walls_and_gates_rose(
    world: &World,
    before: &HashMap<BuildingId, (TeamId, BuildingKind, u32, u32)>,
) {
    let step = reinforcement_step(world);
    for (id, entity) in world.resource::<BuildingIndex>().iter() {
        let building = world.get::<Building>(*entity).expect("indexed building");
        let health = world.get::<Health>(*entity).expect("building health");
        let after = (building.team, building.kind, health.current, health.max);
        if building.team == TEAM && crate::catalog::repairable(building.kind) {
            let kind = building.kind;
            let expected = crate::catalog::health_at_step(kind, step);
            assert_eq!(
                after,
                (building.team, kind, expected, expected),
                "{id:?} {kind:?} must sit at step-{step} health"
            );
        } else {
            let kind = building.kind;
            assert_eq!(
                Some(&after),
                before.get(id),
                "{id:?} {kind:?} must be untouched"
            );
        }
    }
    assert_eq!(
        world.resource::<BuildingIndex>().iter().count(),
        before.len()
    );
}

#[test]
fn purchase_charges_once_and_raises_every_team_one_wall_and_gate() {
    let (mut world, mut map) = survival_world();
    // One unfinished site placed at step 0 rides the upgrade with the rest.
    let site_cell = open_interior_site(&map);
    let placed = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TEAM,
            kind: BuildingKind::Wall,
            anchor: site_cell,
        },
    );
    assert_eq!(placed.reject, None, "wall placement rejected: {placed:?}");
    let (_, site_entity) = building_at_cell(&world, site_cell);
    assert_eq!(health_of(&world, site_entity), (2_400, 2_400));

    // A Team-2 bystander Wall and every other building stay untouched.
    let bystander_cell = open_ground_outside_city(&map);
    let bystander = spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(2),
        BuildingKind::Wall,
        bystander_cell,
    );

    team_scrap(&mut world, 5_000);
    let stockpile_before = stockpile_of(&world);
    let census_before = building_census(&world);
    buy_step(&mut world, &mut map);

    assert_eq!(reinforcement_step(&world), 1);
    let stockpile_after = stockpile_of(&world);
    assert_eq!(
        stockpile_before.scrap - stockpile_after.scrap,
        1_500,
        "the step debits exactly its price, once"
    );
    assert_eq!(stockpile_after.food, stockpile_before.food);
    assert_eq!(stockpile_after.coal, stockpile_before.coal);
    assert_eq!(stockpile_after.crystals, stockpile_before.crystals);

    assert_only_walls_and_gates_rose(&world, &census_before);
    let bystander_entity = world
        .resource::<BuildingIndex>()
        .entity(bystander)
        .expect("bystander indexed");
    assert_eq!(health_of(&world, bystander_entity), (2_400, 2_400));
    assert_eq!(health_of(&world, site_entity), (3_600, 3_600));
}

#[test]
fn reinforcement_scales_damage_with_the_health_share() {
    let (mut world, mut map) = survival_world();
    team_scrap(&mut world, 1_500);
    let (_, gate_entity) = building_at_cell(&world, starting_wall_gates()[0]);
    world.get_mut::<Health>(gate_entity).unwrap().current = 300;
    let (_, wall_entity) = building_at_cell(&world, wall_beside_first_gate());
    world.get_mut::<Health>(wall_entity).unwrap().current = 2_399;

    buy_step(&mut world, &mut map);

    // Half damage stays half; one health short of full stays short (the
    // floored share never rounds up to a free repair).
    assert_eq!(health_of(&world, gate_entity), (450, 900));
    assert_eq!(health_of(&world, wall_entity), (3_598, 3_600));
}

#[test]
fn a_wall_placed_and_a_gate_rebuilt_after_a_step_start_at_its_health() {
    let (mut world, mut map) = survival_world();
    team_scrap(&mut world, 1_500 + 3_000 + 10 + 30);
    buy_step(&mut world, &mut map);
    buy_step(&mut world, &mut map);
    assert_eq!(reinforcement_step(&world), 2);

    // A player-placed Wall starts at the bought step's health.
    let site_cell = open_interior_site(&map);
    let placed = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TEAM,
            kind: BuildingKind::Wall,
            anchor: site_cell,
        },
    );
    assert_eq!(placed.reject, None, "wall placement rejected: {placed:?}");
    let (_, site_entity) = building_at_cell(&world, site_cell);
    assert_eq!(health_of(&world, site_entity), (4_800, 4_800));

    // A Gate the workers rebuild starts at the bought step's health too.
    let gate_cell = starting_wall_gates()[0];
    let (old_gate, old_entity) = building_at_cell(&world, gate_cell);
    destroy_building(&mut world, &mut map, old_entity);
    let scrap_before = stockpile_of(&world).scrap;
    step_worker_sweep(&mut world, &mut map);
    let (new_gate, new_entity) = building_at_cell(&world, gate_cell);
    assert_ne!(new_gate, old_gate, "the sweep placed a fresh Gate");
    assert_eq!(health_of(&world, new_entity), (1_200, 1_200));
    assert_eq!(
        stockpile_of(&world).scrap,
        scrap_before - 30,
        "the rebuild still costs the Gate's own price"
    );
    assert_eq!(reinforcement_step(&world), 2);
}

#[test]
fn repair_on_a_reinforced_wall_keeps_the_step0_rate_and_finishes_full() {
    let (mut world, mut map) = survival_world();
    team_scrap(&mut world, 1_500 + 3_000 + 5_000 + 15);
    for _ in 0..crate::catalog::REINFORCEMENT_MAX_STEP {
        buy_step(&mut world, &mut map);
    }
    let (_, wall_entity) = building_at_cell(&world, wall_beside_first_gate());
    world.get_mut::<Health>(wall_entity).unwrap().current = 3_600;

    // 3,600 damage at the unchanged 240 hp per Scrap costs exactly the 15
    // Scrap left after the three purchases and ends exactly at full.
    step_construction(&mut world, &map, 0.0);
    step_worker_sweep(&mut world, &mut map);
    let mut healed = false;
    for _ in 0..3_000 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
        let health = world.get::<Health>(wall_entity).unwrap();
        healed = health.current == health.max;
        if healed {
            break;
        }
    }
    assert!(healed, "the reinforced wall never healed back to full");
    assert_eq!(health_of(&world, wall_entity), (7_200, 7_200));
    assert_eq!(
        stockpile_of(&world).scrap,
        0,
        "3,600 damage must cost exactly 15 Scrap at the step-0 rate"
    );
}

#[test]
fn a_step3_gate_outlasts_a_step0_gate_under_the_same_attack() {
    let step0_ticks = siege_ticks(0);
    let step3_ticks = siege_ticks(3);
    assert!(
        step3_ticks as f64 >= 2.5 * step0_ticks as f64,
        "a step-3 Gate stood {step3_ticks} ticks, a step-0 Gate {step0_ticks}"
    );
}

/// Ticks of `step_combat` until an identical adjacent Brute kills the Gate,
/// with `step` bought first through the real command.
fn siege_ticks(step: u32) -> u64 {
    let mut world = World::new();
    let mut economy = TeamEconomy::default();
    economy.insert_team(
        TEAM,
        ResourceStockpile {
            scrap: 9_500,
            ..ResourceStockpile::default()
        },
    );
    world.insert_resource(economy);
    world.insert_resource(IdAllocator::new(10, 10, 10));
    let mut map = GridMap::new(64, 64);
    let gate = spawn_completed_building(
        &mut world,
        &mut map,
        TEAM,
        BuildingKind::Gate,
        GridPos::new(10, 10),
    );
    for _ in 0..step {
        buy_step(&mut world, &mut map);
    }
    let gate_entity = world.resource::<BuildingIndex>().entity(gate).unwrap();
    let expected_max = crate::catalog::health_at_step(BuildingKind::Gate, step);
    assert_eq!(health_of(&world, gate_entity), (expected_max, expected_max));
    spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(2),
        map.cell_center(GridPos::new(10, 9)),
        UnitKind::Brute,
        unit_spec(UnitKind::Brute).speed,
    );
    let ordered = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Attack {
            issuer: TeamId(2),
            units: vec![UnitId(1)],
            target: CombatTarget::Building(gate),
        },
    );
    assert_eq!(ordered.reject, None, "siege order rejected: {ordered:?}");

    let mut ticks = 0_u64;
    while world.resource::<BuildingIndex>().entity(gate).is_some() {
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
        ticks += 1;
        assert!(ticks < 10_000, "the siege never ended");
    }
    ticks
}

#[test]
fn refusals_change_nothing() {
    let (mut world, mut map) = survival_world();
    let (_, gate_entity) = building_at_cell(&world, starting_wall_gates()[0]);

    // Too little Scrap.
    team_scrap(&mut world, 1_499);
    let stockpile_before = stockpile_of(&world);
    let gate_health = health_of(&world, gate_entity);
    let result = reinforce(&mut world, &mut map, TEAM);
    assert_eq!(result.reject, Some(RejectReason::InsufficientResources));
    assert_eq!(reinforcement_step(&world), 0);
    assert_eq!(stockpile_of(&world), stockpile_before);
    assert_eq!(health_of(&world, gate_entity), gate_health);

    // A Team-2 order. Issued while the step is still below the last and
    // Team 2 can pay, so only the Team-1-only gate stands between this
    // order and a spend — deleting that check must fail this test.
    world.resource_mut::<TeamEconomy>().insert_team(
        TeamId(2),
        ResourceStockpile {
            scrap: 1_500,
            ..ResourceStockpile::default()
        },
    );
    let team2_stockpile_before = world.resource::<TeamEconomy>().0[&TeamId(2)].stockpile;
    let team1_stockpile_before = stockpile_of(&world);
    let gate_health = health_of(&world, gate_entity);
    let result = reinforce(&mut world, &mut map, TeamId(2));
    assert_eq!(result.reject, Some(RejectReason::Locked));
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(2)].stockpile,
        team2_stockpile_before
    );
    assert_eq!(stockpile_of(&world), team1_stockpile_before);
    assert_eq!(health_of(&world, gate_entity), gate_health);
    assert_eq!(reinforcement_step(&world), 0);

    // A step past the last.
    team_scrap(&mut world, 100_000);
    world.insert_resource(Reinforcement {
        step: crate::catalog::REINFORCEMENT_MAX_STEP,
    });
    let stockpile_before = stockpile_of(&world);
    let result = reinforce(&mut world, &mut map, TEAM);
    assert_eq!(result.reject, Some(RejectReason::Locked));
    assert_eq!(
        reinforcement_step(&world),
        crate::catalog::REINFORCEMENT_MAX_STEP
    );
    assert_eq!(stockpile_of(&world), stockpile_before);
    assert_eq!(health_of(&world, gate_entity), gate_health);

    // Outside play.
    world.insert_resource(MatchSession {
        phase: MatchPhase::Paused,
    });
    let stockpile_before = stockpile_of(&world);
    let result = reinforce(&mut world, &mut map, TEAM);
    assert_eq!(result.reject, Some(RejectReason::SessionLocked));
    assert_eq!(stockpile_of(&world), stockpile_before);
    assert_eq!(health_of(&world, gate_entity), gate_health);
    assert_eq!(
        reinforcement_step(&world),
        crate::catalog::REINFORCEMENT_MAX_STEP
    );
}

#[test]
fn clearing_the_match_returns_to_step0() {
    let (mut world, mut map) = survival_world();
    team_scrap(&mut world, 1_500);
    buy_step(&mut world, &mut map);
    assert_eq!(reinforcement_step(&world), 1);

    clear_match_world(&mut world);
    assert!(world.get_resource::<Reinforcement>().is_none());
    assert_eq!(reinforcement_step(&world), 0);
}
