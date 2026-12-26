use bevy::prelude::World;

use super::*;
use crate::buildings::BuildingIndex;
use crate::combat::{CombatOrder, CombatTarget, LostGates, destroy_building};
use crate::economy::WorkerTask;
use crate::movement::{SIM_STEP_SECONDS, step_movement};
use crate::visibility::{VisibilityMap, refresh_visibility};

fn open_map() -> GridMap {
    GridMap::new(24, 24)
}

fn open_map_small() -> GridMap {
    GridMap::new(6, 6)
}

fn move_command(issuer: TeamId, units: Vec<UnitId>, target: Vec2) -> PlayerCommand {
    PlayerCommand::Units(UnitCommand {
        issuer,
        units,
        kind: UnitCommandKind::Move { target },
    })
}

fn stop_command(issuer: TeamId, units: Vec<UnitId>) -> PlayerCommand {
    PlayerCommand::Units(UnitCommand {
        issuer,
        units,
        kind: UnitCommandKind::Stop,
    })
}

fn test_order(map: &GridMap, waypoint: Vec2) -> MoveOrder {
    MoveOrder {
        waypoints: vec![waypoint],
        next: 0,
        goal: map.world_to_cell(waypoint),
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    }
}

#[test]
fn enemy_units_are_rejected_without_mutating_their_order() {
    let mut world = World::new();
    let mut map = open_map();
    let enemy = spawn_unit(
        &mut world,
        UnitId(9),
        TeamId(2),
        Vec2::new(2.5, 2.5),
        UnitKind::Worker,
        6.0,
    );
    world
        .entity_mut(enemy)
        .insert(test_order(&map, Vec2::new(3.5, 2.5)));

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(9)], Vec2::new(18.5, 18.5)),
    );

    assert_eq!(
        outcome.rejected_units,
        vec![(UnitId(9), RejectReason::NotOwned)]
    );
    assert_eq!(
        world.get::<MoveOrder>(enemy).unwrap().waypoints,
        vec![Vec2::new(3.5, 2.5)]
    );
}

#[test]
fn replacement_move_discards_the_previous_route() {
    let mut world = World::new();
    let mut map = open_map();
    let unit = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(1.5, 1.5),
        UnitKind::Worker,
        6.0,
    );
    world
        .entity_mut(unit)
        .insert(test_order(&map, Vec2::new(3.5, 1.5)));

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(1)], Vec2::new(19.5, 19.5)),
    );

    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    let order = world.get::<MoveOrder>(unit).expect("replacement order");
    assert_eq!(order.waypoints.last().copied(), Some(Vec2::new(19.5, 19.5)));
    assert_ne!(order.waypoints, vec![Vec2::new(3.5, 1.5)]);
}

#[test]
fn stop_removes_an_active_move_order() {
    let mut world = World::new();
    let mut map = open_map();
    let unit = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(1.5, 1.5),
        UnitKind::Worker,
        6.0,
    );
    world
        .entity_mut(unit)
        .insert(test_order(&map, Vec2::new(8.5, 1.5)));

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        stop_command(TeamId(1), vec![UnitId(2)]),
    );

    assert_eq!(outcome.accepted_units, vec![UnitId(2)]);
    assert!(world.get::<MoveOrder>(unit).is_none());
}

#[test]
fn unreachable_units_return_terminal_rejection_without_an_order() {
    let mut world = World::new();
    let mut map = open_map();
    map.set_blocked_rect(GridPos::new(10, 10), GridPos::new(12, 12));
    let unit = spawn_unit(
        &mut world,
        UnitId(3),
        TeamId(1),
        Vec2::new(2.5, 2.5),
        UnitKind::Worker,
        6.0,
    );

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(3)], Vec2::new(11.5, 11.5)),
    );

    assert_eq!(
        outcome.rejected_units,
        vec![(UnitId(3), RejectReason::Unreachable)]
    );
    assert!(world.get::<MoveOrder>(unit).is_none());
}

#[test]
fn group_targets_distinct_walkable_destination_slots() {
    let mut world = World::new();
    let mut map = open_map();
    for id in 1..=4 {
        spawn_unit(
            &mut world,
            UnitId(id),
            TeamId(1),
            Vec2::new(2.5, id as f32 + 1.5),
            UnitKind::Worker,
            6.0,
        );
    }

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(
            TeamId(1),
            vec![UnitId(4), UnitId(2), UnitId(1), UnitId(3)],
            Vec2::new(18.5, 18.5),
        ),
    );

    assert_eq!(
        outcome.accepted_units,
        vec![UnitId(1), UnitId(2), UnitId(3), UnitId(4)]
    );
    let index = world.resource::<UnitIndex>();
    let entities = (1..=4)
        .map(|id| index.entity(UnitId(id)).unwrap())
        .collect::<Vec<_>>();
    let destinations = entities
        .into_iter()
        .map(|entity| {
            let point = world
                .get::<MoveOrder>(entity)
                .unwrap()
                .waypoints
                .last()
                .copied()
                .unwrap();
            map.world_to_cell(point)
        })
        .collect::<HashSet<_>>();

    assert_eq!(destinations.len(), 4);
    assert!(destinations.iter().all(|cell| map.is_walkable(*cell)));
}

#[test]
fn sequential_commands_do_not_collapse_onto_occupied_destination() {
    let mut world = World::new();
    let mut map = open_map();
    let first = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(2.5, 2.5),
        UnitKind::Worker,
        20.0,
    );
    let second = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(2.5, 4.5),
        UnitKind::Worker,
        20.0,
    );

    // Command 1: move the first unit to the target.
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(1)], Vec2::new(18.5, 18.5)),
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    for _ in 0..200 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
    }
    assert!(
        world.get::<MoveOrder>(first).is_none(),
        "first unit should have arrived"
    );

    // Command 2: move the second unit to the SAME target.
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(2)], Vec2::new(18.5, 18.5)),
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(2)]);
    for _ in 0..200 {
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
    }
    assert!(
        world.get::<MoveOrder>(second).is_none(),
        "second unit should have arrived"
    );

    let first_pos = world.get::<SimPosition>(first).unwrap().current;
    let second_pos = world.get::<SimPosition>(second).unwrap().current;
    assert!(
        first_pos.distance(second_pos) >= 0.9,
        "units collapsed at first={first_pos:?} second={second_pos:?}"
    );
}

#[test]
fn destination_slots_keep_scanning_past_reserved_candidates() {
    let mut world = World::new();
    let mut map = open_map();
    // Reserve the four closest destination candidates (the target cell and
    // the first three ring-1 cells in slot order) with units that are not part
    // of the command, so a fixed 4*units.len() slot list would be exhausted
    // and the one-unit command would be rejected as unreachable.
    let target_cell = map.world_to_cell(Vec2::new(18.5, 18.5));
    let reserved = [
        target_cell,
        GridPos::new(17, 17),
        GridPos::new(18, 17),
        GridPos::new(19, 17),
    ];
    for (i, cell) in reserved.iter().enumerate() {
        spawn_unit(
            &mut world,
            UnitId(100 + i as u32),
            TeamId(2),
            map.cell_center(*cell),
            UnitKind::Worker,
            6.0,
        );
    }
    let unit = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(2.5, 2.5),
        UnitKind::Worker,
        6.0,
    );

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(1)], Vec2::new(18.5, 18.5)),
    );

    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    let order = world.get::<MoveOrder>(unit).expect("order accepted");
    assert!(
        !reserved.contains(&order.goal),
        "unit settled on a reserved candidate {:?}",
        order.goal
    );
    assert!(map.is_walkable(order.goal));
}

#[test]
fn unreachable_move_preserves_an_active_order() {
    let mut world = World::new();
    let mut map = open_map();
    map.set_blocked_rect(GridPos::new(10, 10), GridPos::new(12, 12));
    let unit = spawn_unit(
        &mut world,
        UnitId(4),
        TeamId(1),
        Vec2::new(2.5, 2.5),
        UnitKind::Worker,
        6.0,
    );
    world
        .entity_mut(unit)
        .insert(test_order(&map, Vec2::new(3.5, 2.5)));

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(4)], Vec2::new(11.5, 11.5)),
    );

    assert_eq!(
        outcome.rejected_units,
        vec![(UnitId(4), RejectReason::Unreachable)]
    );
    assert_eq!(
        world.get::<MoveOrder>(unit).unwrap().waypoints,
        vec![Vec2::new(3.5, 2.5)]
    );
}

#[test]
fn unreachable_route_preserves_an_active_order() {
    let mut world = World::new();
    let mut map = open_map();
    // Wall off the unit from the target region so the target is walkable
    // but no destination slot is reachable.
    map.set_blocked_rect(GridPos::new(0, 3), GridPos::new(23, 3));
    let unit = spawn_unit(
        &mut world,
        UnitId(5),
        TeamId(1),
        Vec2::new(2.5, 2.5),
        UnitKind::Worker,
        6.0,
    );
    world
        .entity_mut(unit)
        .insert(test_order(&map, Vec2::new(1.5, 2.5)));

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(5)], Vec2::new(5.5, 5.5)),
    );

    assert_eq!(
        outcome.rejected_units,
        vec![(UnitId(5), RejectReason::Unreachable)]
    );
    assert_eq!(
        world.get::<MoveOrder>(unit).unwrap().waypoints,
        vec![Vec2::new(1.5, 2.5)]
    );
}

#[test]
fn rejected_unit_keeps_its_destination_reserved_from_accepted_sibling() {
    let mut world = World::new();
    let mut map = open_map();
    let target = Vec2::new(18.5, 18.5);
    let target_cell = map.world_to_cell(target);

    // Unit A is on the right side and can reach the target.
    let a = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(18.5, 2.5),
        UnitKind::Worker,
        12.0,
    );
    // Unit B is walled into a pocket on the left so it is Unreachable, but
    // it already holds a MoveOrder to the target cell. B must keep that goal
    // reserved so the accepted A is not sent to the same cell.
    for cell in [
        GridPos::new(3, 2),
        GridPos::new(2, 3),
        GridPos::new(1, 2),
        GridPos::new(2, 1),
    ] {
        map.set_blocked(cell, true);
    }
    let b = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(2.5, 2.5),
        UnitKind::Worker,
        12.0,
    );
    world.entity_mut(b).insert(MoveOrder {
        waypoints: vec![map.cell_center(target_cell)],
        next: 0,
        goal: target_cell,
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(1), UnitId(2)], target),
    );

    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    assert_eq!(
        outcome.rejected_units,
        vec![(UnitId(2), RejectReason::Unreachable)]
    );

    // A must not have been assigned the target cell B is already moving to.
    let a_goal = world.get::<MoveOrder>(a).expect("A accepted an order").goal;
    assert_ne!(
        a_goal, target_cell,
        "accepted unit took the rejected unit's goal"
    );

    // B keeps its existing order to the target cell unchanged.
    let b_order = world.get::<MoveOrder>(b).expect("B keeps its order");
    assert_eq!(b_order.goal, target_cell);
    assert_eq!(b_order.waypoints, vec![map.cell_center(target_cell)]);
}

#[test]
fn approach_slots_stay_on_the_immediate_perimeter() {
    let mut map = GridMap::new(8, 8);
    let footprint = Footprint::new(GridPos::new(3, 3), 2, 2);
    for cell in footprint.cells() {
        map.set_blocked(cell, true);
    }

    let used = std::collections::HashSet::new();
    let slots = approach_slots(&map, footprint, &used, 8);

    assert!(!slots.is_empty());
    assert!(slots.iter().all(|slot| map.is_walkable(*slot)));
    assert!(
        slots
            .iter()
            .all(|slot| footprint.is_immediately_adjacent(*slot))
    );
    assert!(slots.iter().all(|slot| !footprint.cells().contains(slot)));
}

#[test]
fn stop_rejects_foreign_units_and_preserves_their_orders() {
    let mut world = World::new();
    let mut map = open_map();
    let enemy = spawn_unit(
        &mut world,
        UnitId(9),
        TeamId(2),
        Vec2::new(2.5, 2.5),
        UnitKind::Worker,
        6.0,
    );
    world
        .entity_mut(enemy)
        .insert(test_order(&map, Vec2::new(3.5, 2.5)));

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        stop_command(TeamId(1), vec![UnitId(9)]),
    );

    assert_eq!(outcome.accepted_units, Vec::<UnitId>::new());
    assert_eq!(
        outcome.rejected_units,
        vec![(UnitId(9), RejectReason::NotOwned)]
    );
    assert!(
        world.get::<MoveOrder>(enemy).is_some(),
        "a rejected Stop must not cancel the unit's activity"
    );
}

#[test]
fn move_never_assigns_a_non_commanded_units_existing_goal() {
    let mut world = World::new();
    let mut map = open_map();
    let mover = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(1.5, 1.5),
        UnitKind::Worker,
        6.0,
    );
    let other = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(4.5, 1.5),
        UnitKind::Worker,
        6.0,
    );
    let claimed = GridPos::new(12, 12);
    world
        .entity_mut(other)
        .insert(test_order(&map, map.cell_center(claimed)));
    let claimed_center = map.cell_center(claimed);

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(1)], claimed_center),
    );

    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    let order = world.get::<MoveOrder>(mover).expect("replacement order");
    assert_ne!(
        order.goal, claimed,
        "the mover must not be sent onto a goal a non-commanded unit already claims"
    );
    assert_eq!(
        world.get::<MoveOrder>(other).unwrap().goal,
        claimed,
        "the uncommanded unit keeps its own route"
    );
}

#[test]
fn group_move_never_targets_a_cell_another_commanded_unit_stands_on() {
    let mut world = World::new();
    let mut map = open_map();
    let a = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(10.5, 10.5),
        UnitKind::Worker,
        6.0,
    );
    let b = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(12.5, 10.5),
        UnitKind::Worker,
        6.0,
    );
    let b_cell = GridPos::new(12, 10);

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(1), UnitId(2)], Vec2::new(12.5, 10.5)),
    );

    assert_eq!(outcome.accepted_units, vec![UnitId(1), UnitId(2)]);
    assert!(outcome.rejected_units.is_empty());
    let goal_a = world
        .get::<MoveOrder>(a)
        .expect("the displaced unit moves")
        .goal;
    assert_ne!(
        goal_a, b_cell,
        "the mover is never sent onto a cell a commanded sibling still holds"
    );
    assert!(
        world.get::<MoveOrder>(b).is_none(),
        "the unit already standing on the target keeps its place"
    );
}

#[test]
fn spawn_unit_attaches_catalogue_health_and_ready_cooldown() {
    let mut world = World::new();
    let worker = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(1.5, 1.5),
        UnitKind::Worker,
        6.0,
    );
    let guard = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(2.5, 1.5),
        UnitKind::Guard,
        6.0,
    );

    let worker_health = world.get::<Health>(worker).expect("worker health");
    assert_eq!(
        worker_health,
        &Health {
            current: 50,
            max: 50
        }
    );
    let guard_health = world.get::<Health>(guard).expect("guard health");
    assert_eq!(
        guard_health,
        &Health {
            current: 100,
            max: 100
        }
    );
    assert_eq!(
        world.get::<AttackCooldown>(worker),
        Some(&AttackCooldown::default())
    );
    assert_eq!(
        world.get::<AttackCooldown>(guard),
        Some(&AttackCooldown::default())
    );
}

#[test]
fn reject_reason_variants_stay_append_ordered() {
    // `RejectReason` discriminants leak to Godot as numeric reject codes
    // (`reason as i32`). Deleting `FarmOccupied` (formerly index 12) renumbered
    // every later variant down by one; these pins lock the post-deletion wire
    // values asserted by the GDScript smokes.
    assert_eq!(RejectReason::Locked as i32, 7);
    assert_eq!(RejectReason::PopulationFull as i32, 12);
    assert_eq!(RejectReason::NoSpawnSpace as i32, 13);
    assert_eq!(RejectReason::NotCombatant as i32, 14);
    assert_eq!(RejectReason::TargetMissing as i32, 15);
    assert_eq!(RejectReason::InvalidTarget as i32, 16);
    assert_eq!(RejectReason::SessionLocked as i32, 17);
    assert_eq!(RejectReason::Unexplored as i32, 18);
    assert!(RejectReason::SessionLocked as i32 > RejectReason::NoSpawnSpace as i32);
    assert!(RejectReason::SessionLocked as i32 > RejectReason::UnknownUnit as i32);
    assert_ne!(RejectReason::SessionLocked, RejectReason::Locked);
}

#[test]
fn rejected_attack_commands_leave_unit_state_untouched() {
    // Validation precedes any mutation: a rejected Attack/AttackMove keeps
    // the unit's whole worker/movement/combat state.
    let mut world = World::new();
    let mut map = open_map();
    let guard = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(2.5, 2.5),
        UnitKind::Guard,
        6.0,
    );
    let teammate = spawn_unit(
        &mut world,
        UnitId(3),
        TeamId(1),
        Vec2::new(3.5, 2.5),
        UnitKind::Guard,
        6.0,
    );
    let worker = spawn_unit(
        &mut world,
        UnitId(4),
        TeamId(1),
        Vec2::new(4.5, 2.5),
        UnitKind::Worker,
        6.0,
    );
    world.entity_mut(guard).insert((
        WorkerTask::Idle,
        CombatOrder::Attack {
            target: CombatTarget::Unit(UnitId(2)),
            last_target_cell: None,
        },
        test_order(&map, Vec2::new(3.5, 2.5)),
    ));

    let missing = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Attack {
            issuer: TeamId(1),
            units: vec![UnitId(1)],
            target: CombatTarget::Unit(UnitId(9)),
        },
    );
    let friendly_fire = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Attack {
            issuer: TeamId(1),
            units: vec![UnitId(1)],
            target: CombatTarget::Unit(UnitId(3)),
        },
    );
    let worker_attack = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Attack {
            issuer: TeamId(1),
            units: vec![UnitId(4)],
            target: CombatTarget::Unit(UnitId(9)),
        },
    );
    let worker_attack_move = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Units(UnitCommand {
            issuer: TeamId(1),
            units: vec![UnitId(4)],
            kind: UnitCommandKind::AttackMove {
                target: Vec2::new(12.5, 12.5),
            },
        }),
    );

    assert_eq!(missing.accepted_units, Vec::<UnitId>::new());
    assert_eq!(
        missing.rejected_units,
        vec![(UnitId(1), RejectReason::TargetMissing)]
    );
    assert_eq!(
        friendly_fire.rejected_units,
        vec![(UnitId(1), RejectReason::InvalidTarget)]
    );
    assert_eq!(
        worker_attack.rejected_units,
        vec![(UnitId(4), RejectReason::NotCombatant)]
    );
    assert_eq!(
        worker_attack_move.rejected_units,
        vec![(UnitId(4), RejectReason::NotCombatant)]
    );
    assert!(
        world.get::<WorkerTask>(guard).is_some(),
        "a rejected attack must not clear the task"
    );
    assert!(
        world.get::<MoveOrder>(guard).is_some(),
        "a rejected attack must not clear the route"
    );
    assert_eq!(
        world.get::<CombatOrder>(guard),
        Some(&CombatOrder::Attack {
            target: CombatTarget::Unit(UnitId(2)),
            last_target_cell: None,
        }),
        "a rejected attack must not touch combat intent"
    );
    assert!(world.get::<CombatOrder>(worker).is_none());
    assert!(world.get::<CombatOrder>(teammate).is_none());
}

#[test]
fn workers_reject_attack_commands_as_noncombatants() {
    let mut world = World::new();
    let mut map = open_map();
    let worker = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(2.5, 2.5),
        UnitKind::Worker,
        6.0,
    );
    let enemy = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(10.5, 10.5),
        UnitKind::Guard,
        6.0,
    );

    let attack = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Attack {
            issuer: TeamId(1),
            units: vec![UnitId(1)],
            target: CombatTarget::Unit(UnitId(2)),
        },
    );
    let attack_move = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Units(UnitCommand {
            issuer: TeamId(1),
            units: vec![UnitId(1)],
            kind: UnitCommandKind::AttackMove {
                target: Vec2::new(12.5, 12.5),
            },
        }),
    );

    assert_eq!(
        attack.rejected_units,
        vec![(UnitId(1), RejectReason::NotCombatant)]
    );
    assert_eq!(
        attack_move.rejected_units,
        vec![(UnitId(1), RejectReason::NotCombatant)]
    );
    assert!(world.get::<CombatOrder>(worker).is_none());
    assert!(world.get::<MoveOrder>(worker).is_none());
    assert!(world.get::<Health>(enemy).is_some());
}

#[test]
fn accepted_attack_cancels_prior_activity_and_installs_combat_order() {
    let mut world = World::new();
    let mut map = open_map();
    let guard = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(2.5, 2.5),
        UnitKind::Guard,
        6.0,
    );
    let enemy = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(10.5, 10.5),
        UnitKind::Guard,
        6.0,
    );
    world
        .entity_mut(guard)
        .insert(test_order(&map, Vec2::new(3.5, 2.5)));

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Attack {
            issuer: TeamId(1),
            units: vec![UnitId(1)],
            target: CombatTarget::Unit(UnitId(2)),
        },
    );

    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    assert!(outcome.rejected_units.is_empty());
    assert_eq!(
        world.get::<CombatOrder>(guard),
        Some(&CombatOrder::Attack {
            target: CombatTarget::Unit(UnitId(2)),
            last_target_cell: None,
        })
    );
    assert!(
        world.get::<MoveOrder>(guard).is_none(),
        "acceptance cancels the unit's prior route"
    );
    assert!(world.get::<MoveOrder>(enemy).is_none());
}

#[test]
fn accepted_attack_move_installs_destination_and_combat_order() {
    let mut world = World::new();
    let mut map = open_map();
    let guard = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(2.5, 2.5),
        UnitKind::Guard,
        6.0,
    );

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Units(UnitCommand {
            issuer: TeamId(1),
            units: vec![UnitId(1)],
            kind: UnitCommandKind::AttackMove {
                target: Vec2::new(18.5, 18.5),
            },
        }),
    );

    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    assert_eq!(
        world.get::<CombatOrder>(guard),
        Some(&CombatOrder::AttackMove {
            destination: GridPos::new(18, 18),
            target: None,
            last_target_cell: None,
        })
    );
    let order = world
        .get::<MoveOrder>(guard)
        .expect("an accepted attack-move routes toward its destination");
    assert_eq!(order.goal, GridPos::new(18, 18));
}

/// Fog privacy at the Move reservation seam: a hidden enemy standing on the
/// only reachable destination cell must not surface as an `Unreachable`
/// reject — hidden units reserve nothing, the worker is assigned the cell
/// and the collision resolves physically. Making the enemy visible flips
/// the outcome, proving the filter (not the map) decided it.
#[test]
fn hidden_units_do_not_reserve_move_destinations() {
    let mut world = World::new();
    let mut map = open_map_small();
    // One corridor ending at the target cell: (0,0) → (3,3).
    for x in 0..6 {
        for y in 0..6 {
            map.set_blocked(GridPos::new(x, y), true);
        }
    }
    for cell in [
        GridPos::new(0, 0),
        GridPos::new(1, 0),
        GridPos::new(2, 0),
        GridPos::new(3, 0),
        GridPos::new(3, 1),
        GridPos::new(3, 2),
        GridPos::new(3, 3),
    ] {
        map.set_blocked(cell, false);
    }
    spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        map.cell_center(GridPos::new(0, 0)),
        UnitKind::Worker,
        6.0,
    );
    spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        map.cell_center(GridPos::new(3, 3)),
        UnitKind::Worker,
        6.0,
    );
    // Runtime fog with no reveal: cell (3,3) is invisible to Team 1, so the
    // enemy on it is hidden.
    world.insert_resource(VisibilityMap::default());

    let target = map.cell_center(GridPos::new(3, 3));
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(1)], target),
    );

    assert_eq!(
        outcome.accepted_units,
        vec![UnitId(1)],
        "a hidden occupant never reserves the destination"
    );
    assert_eq!(
        world
            .get::<MoveOrder>(world.resource::<UnitIndex>().entity(UnitId(1)).unwrap())
            .unwrap()
            .goal,
        GridPos::new(3, 3)
    );

    // Control: once the corridor is on camera the same enemy reserves its
    // cell, so a second mover is assigned the neighboring cell instead of
    // the occupied endpoint.
    refresh_visibility(&mut world, &map);
    spawn_unit(
        &mut world,
        UnitId(3),
        TeamId(1),
        map.cell_center(GridPos::new(2, 0)),
        UnitKind::Worker,
        6.0,
    );
    let target = map.cell_center(GridPos::new(3, 3));
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(3)], target),
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(3)]);
    assert_eq!(
        world
            .get::<MoveOrder>(world.resource::<UnitIndex>().entity(UnitId(3)).unwrap())
            .unwrap()
            .goal,
        GridPos::new(3, 2),
        "a visible occupant still reserves the destination — the mover spreads to the neighbor"
    );
}

/// Fog privacy on the goal seam: a hidden enemy's `MoveOrder` goal is
/// private intent no foreign team can observe, so it must never reserve a
/// destination against the issuer — not even when the goal cell sits inside
/// the issuer's current vision, where admitting it would map the unseen
/// unit's heading through a displaced or rejected move.
#[test]
fn hidden_enemy_move_goal_does_not_reserve_a_visible_destination() {
    let mut world = World::new();
    let mut map = open_map();
    let mover = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(2.5, 2.5),
        UnitKind::Worker,
        6.0,
    );
    let enemy = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(20.5, 20.5),
        UnitKind::Worker,
        6.0,
    );
    world.entity_mut(enemy).insert(MoveOrder {
        waypoints: vec![Vec2::new(8.5, 8.5)],
        next: 0,
        goal: GridPos::new(8, 8),
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });
    world.insert_resource(VisibilityMap::default());
    refresh_visibility(&mut world, &map);
    // Premise: the claimed goal is on camera; the enemy holding it is not.
    assert!(crate::visibility::visible_to(
        &world,
        TeamId(1),
        GridPos::new(8, 8)
    ));
    assert!(!crate::visibility::visible_to(
        &world,
        TeamId(1),
        GridPos::new(20, 20)
    ));

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(1)], Vec2::new(8.5, 8.5)),
    );

    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    assert_eq!(
        world.get::<MoveOrder>(mover).unwrap().goal,
        GridPos::new(8, 8),
        "an unseen enemy's goal must not displace the destination"
    );
}

/// Isolates cell (11,11) behind blocked neighbours so it stays walkable but
/// unreachable — the shape that forces `plan_move_route` past its head
/// candidate into the reachability probe.
fn enclosed_target_map() -> GridMap {
    let mut map = open_map();
    for cell in [
        GridPos::new(10, 11),
        GridPos::new(11, 10),
        GridPos::new(12, 11),
        GridPos::new(11, 12),
    ] {
        map.set_blocked(cell, true);
    }
    map
}

fn attack_move(issuer: TeamId, id: UnitId, target: Vec2) -> PlayerCommand {
    PlayerCommand::Units(UnitCommand {
        issuer,
        units: vec![id],
        kind: UnitCommandKind::AttackMove { target },
    })
}

#[test]
fn attack_move_falls_through_to_a_later_reachable_candidate() {
    // The clicked cell is walled off; the first walkable ring candidate is
    // reachable, so the route must land there instead of rejecting.
    let mut world = World::new();
    let mut map = enclosed_target_map();
    let guard = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(2.5, 2.5),
        UnitKind::Guard,
        6.0,
    );

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        attack_move(TeamId(1), UnitId(1), Vec2::new(11.5, 11.5)),
    );

    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    assert_eq!(
        world.get::<MoveOrder>(guard).map(|order| order.goal),
        Some(GridPos::new(10, 10)),
        "first reachable ring candidate in destination order wins"
    );
    // The installed route must be the canonical A* route to the chosen
    // slot — reachability probing may pick the slot but never rewrites
    // the path.
    let canonical: Vec<Vec2> = map
        .find_path(TeamId(1), GridPos::new(2, 2), GridPos::new(10, 10))
        .expect("canonical route to the chosen slot")
        .into_iter()
        .skip(1)
        .map(|cell| map.cell_center(cell))
        .collect();
    assert_eq!(
        world
            .get::<MoveOrder>(guard)
            .map(|order| order.waypoints.clone()),
        Some(canonical),
        "installed waypoints must equal the canonical A* route"
    );
}

#[test]
fn attack_move_skips_an_unreachable_first_rest_candidate() {
    // (10,10) stays walkable but is enclosed, so it heads the rest list
    // yet can never be reached; the failed head A* caches its exhausted
    // component and the first reachable candidate in destination order —
    // (12,10) — wins through component membership, with exactly one
    // canonical A* for the chosen slot.
    let mut world = World::new();
    let mut map = enclosed_target_map();
    for cell in [GridPos::new(9, 10), GridPos::new(10, 9)] {
        map.set_blocked(cell, true);
    }
    let guard = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(2.5, 2.5),
        UnitKind::Guard,
        6.0,
    );

    let base_calls = map.path_call_count();
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        attack_move(TeamId(1), UnitId(1), Vec2::new(11.5, 11.5)),
    );

    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    assert_eq!(
        world.get::<MoveOrder>(guard).map(|order| order.goal),
        Some(GridPos::new(12, 10)),
        "the unreachable first rest candidate yields to the next in order"
    );
    assert_eq!(
        map.path_call_count() - base_calls,
        2,
        "head A* plus one canonical A* — the failed search supplies the component"
    );
}

#[test]
fn attack_move_prefers_candidate_order_over_reachability_distance() {
    // From (22,2) a nearest-first reachability scan reaches (12,10) before
    // (10,10), but destination order still picks (10,10).
    let mut world = World::new();
    let mut map = enclosed_target_map();
    let guard = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(22.5, 2.5),
        UnitKind::Guard,
        6.0,
    );

    let outcome = apply_player_command(
        &mut world,
        &mut map,
        attack_move(TeamId(1), UnitId(1), Vec2::new(11.5, 11.5)),
    );

    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    assert_eq!(
        world.get::<MoveOrder>(guard).map(|order| order.goal),
        Some(GridPos::new(10, 10)),
    );
}

#[test]
fn attack_move_routes_humans_through_gates_and_rejects_aliens() {
    // A wall column splits the map; the only crossing is the gate cell,
    // which is traversable for TeamId(1) but not TeamId(2). The target's
    // own cell is enclosed so both teams must probe past the head candidate.
    let mut map = open_map();
    for y in 0..24 {
        if y != 12 {
            map.set_blocked(GridPos::new(12, y), true);
        }
    }
    assert!(map.set_gate(GridPos::new(12, 12)));
    for cell in [
        GridPos::new(19, 12),
        GridPos::new(21, 12),
        GridPos::new(20, 11),
        GridPos::new(20, 13),
    ] {
        map.set_blocked(cell, true);
    }

    let mut world = World::new();
    let guard = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(2.5, 12.5),
        UnitKind::Guard,
        6.0,
    );
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        attack_move(TeamId(1), UnitId(1), Vec2::new(20.5, 12.5)),
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    let waypoints = &world
        .get::<MoveOrder>(guard)
        .expect("human route")
        .waypoints;
    assert!(
        waypoints.contains(&Vec2::new(12.5, 12.5)),
        "the accepted route must pass through the gate cell"
    );

    let mut world = World::new();
    let alien = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(2.5, 12.5),
        UnitKind::Swarmer,
        8.0,
    );
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        attack_move(TeamId(2), UnitId(2), Vec2::new(20.5, 12.5)),
    );
    assert_eq!(
        outcome.rejected_units,
        vec![(UnitId(2), RejectReason::Unreachable)],
        "aliens cannot traverse the human gate, so every candidate is cut off"
    );
    assert!(world.get::<MoveOrder>(alien).is_none());
}

#[test]
fn attack_move_accepts_a_candidate_on_the_unit_cell() {
    // The unit already stands on the first ring candidate: the failed head
    // search caches a component containing that cell, and the canonical
    // probe accepts it with an empty route.
    let mut world = World::new();
    let mut map = enclosed_target_map();
    let guard = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(10.5, 10.5),
        UnitKind::Guard,
        6.0,
    );

    let base_nodes = map.path_node_count();
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        attack_move(TeamId(1), UnitId(1), Vec2::new(11.5, 11.5)),
    );
    let nodes = map.path_node_count() - base_nodes;

    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    assert_eq!(
        world.get::<CombatOrder>(guard),
        Some(&CombatOrder::AttackMove {
            destination: GridPos::new(10, 10),
            target: None,
            last_target_cell: None,
        }),
    );
    assert!(
        world.get::<MoveOrder>(guard).is_none(),
        "an already-there destination installs no move order"
    );
    // The dominant cost is the head candidate's doomed A* (~the whole
    // 24x24 component). Accepting the unit's own cell must not add another
    // component-scale search.
    assert!(
        nodes < 800,
        "own-cell accept must not pay a second component search: {nodes} nodes"
    );
}

// ---- GRUS-41: Soldiers rest apart ----------------------------------------

fn rest_cell(world: &World, map: &GridMap, entity: Entity) -> GridPos {
    world
        .get::<MoveOrder>(entity)
        .map(|order| order.goal)
        .unwrap_or_else(|| {
            let pos = world.get::<SimPosition>(entity).expect("unit position");
            map.world_to_cell(pos.current)
        })
}

fn chebyshev(a: GridPos, b: GridPos) -> u32 {
    a.x.abs_diff(b.x).max(a.y.abs_diff(b.y))
}

fn assert_all_spaced_two_cells(cells: &[GridPos], label: &str) {
    for i in 0..cells.len() {
        for j in (i + 1)..cells.len() {
            assert!(
                chebyshev(cells[i], cells[j]) >= 2,
                "{label}: soldiers {i} ({:?}) and {j} ({:?}) are closer than 2 cells",
                cells[i],
                cells[j]
            );
        }
    }
}

#[test]
fn thirty_soldiers_rest_two_cells_apart_after_move_and_attack_move() {
    // 30 Guards on Move.
    {
        let mut world = World::new();
        let mut map = GridMap::new(64, 64);
        let mut ids = Vec::new();
        let mut entities = Vec::new();
        for i in 0..30_u32 {
            let id = UnitId(i + 1);
            let cell = GridPos::new(5 + (i as i32 % 10), 5 + (i as i32 / 10));
            entities.push(spawn_unit(
                &mut world,
                id,
                TeamId(1),
                map.cell_center(cell),
                UnitKind::Guard,
                6.0,
            ));
            ids.push(id);
        }
        let target = map.cell_center(GridPos::new(32, 32));
        let outcome =
            apply_player_command(&mut world, &mut map, move_command(TeamId(1), ids, target));
        assert_eq!(outcome.accepted_units.len(), 30);
        assert!(outcome.rejected_units.is_empty());
        let cells: Vec<GridPos> = entities
            .iter()
            .map(|e| rest_cell(&world, &map, *e))
            .collect();
        assert_all_spaced_two_cells(&cells, "Move 30 Guards");
    }

    // 30 Riflemen on AttackMove.
    {
        let mut world = World::new();
        let mut map = GridMap::new(64, 64);
        let mut ids = Vec::new();
        let mut entities = Vec::new();
        for i in 0..30_u32 {
            let id = UnitId(i + 1);
            let cell = GridPos::new(5 + (i as i32 % 10), 5 + (i as i32 / 10));
            entities.push(spawn_unit(
                &mut world,
                id,
                TeamId(1),
                map.cell_center(cell),
                UnitKind::Rifleman,
                6.0,
            ));
            ids.push(id);
        }
        let target = map.cell_center(GridPos::new(32, 32));
        let outcome = apply_player_command(
            &mut world,
            &mut map,
            PlayerCommand::Units(UnitCommand {
                issuer: TeamId(1),
                units: ids,
                kind: UnitCommandKind::AttackMove { target },
            }),
        );
        assert_eq!(outcome.accepted_units.len(), 30);
        assert!(outcome.rejected_units.is_empty());
        let cells: Vec<GridPos> = entities
            .iter()
            .map(|e| rest_cell(&world, &map, *e))
            .collect();
        assert_all_spaced_two_cells(&cells, "AttackMove 30 Riflemen");
    }
}

#[test]
fn two_separate_soldier_orders_to_neighbouring_cells_stay_spaced() {
    let mut world = World::new();
    let mut map = GridMap::new(32, 32);
    let a = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        map.cell_center(GridPos::new(2, 2)),
        UnitKind::Guard,
        6.0,
    );
    let b = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        map.cell_center(GridPos::new(2, 4)),
        UnitKind::Rifleman,
        6.0,
    );
    let t1 = map.cell_center(GridPos::new(15, 15));
    let t2 = map.cell_center(GridPos::new(16, 15));
    assert_eq!(
        apply_player_command(
            &mut world,
            &mut map,
            move_command(TeamId(1), vec![UnitId(1)], t1),
        )
        .accepted_units,
        vec![UnitId(1)]
    );
    assert_eq!(
        apply_player_command(
            &mut world,
            &mut map,
            move_command(TeamId(1), vec![UnitId(2)], t2),
        )
        .accepted_units,
        vec![UnitId(2)]
    );
    let cell_a = rest_cell(&world, &map, a);
    let cell_b = rest_cell(&world, &map, b);
    assert!(
        chebyshev(cell_a, cell_b) >= 2,
        "separate neighbouring orders must rest >= 2 apart: {cell_a:?} vs {cell_b:?}"
    );
}

#[test]
fn soldier_group_sent_just_inside_gate_stays_inside_wall() {
    let fixture = crate::fixture::MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    crate::fixture::seed_survival(&mut world, &mut map, &fixture);
    let interior = starting_wall_interior();
    let north_gate = crate::fixture::starting_wall_gates()[0];
    let target = GridPos::new(north_gate.x, north_gate.y + 1);
    assert!(interior.contains(target));

    let mut ids = Vec::new();
    let mut entities = Vec::new();
    for i in 0..16_u32 {
        let id = UnitId(100 + i);
        let cell = GridPos::new(
            north_gate.x - 4 + (i as i32 % 8),
            north_gate.y + 12 + (i as i32 / 8),
        );
        entities.push(spawn_unit(
            &mut world,
            id,
            TeamId(1),
            map.cell_center(cell),
            UnitKind::Guard,
            6.0,
        ));
        ids.push(id);
    }
    let target_pos = map.cell_center(target);
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), ids, target_pos),
    );
    assert_eq!(outcome.accepted_units.len(), 16);
    for entity in entities {
        let goal = rest_cell(&world, &map, entity);
        assert!(
            interior.contains(goal),
            "soldier ordered just inside Gate spilled outside interior: {goal:?}"
        );
    }
}

#[test]
fn soldiers_starting_away_from_gate_accept_gate_target_and_arrive_inside() {
    let fixture = crate::fixture::MapFixture::battlefield();
    let north_gate = crate::fixture::starting_wall_gates()[0];
    let city = starting_city_area();

    for use_attack_move in [false, true] {
        let mut map = fixture.map.clone();
        let mut world = World::new();
        crate::fixture::seed_survival(&mut world, &mut map, &fixture);
        assert!(map.is_gate(north_gate));

        let mut ids = Vec::new();
        let mut entities = Vec::new();
        for i in 0..6_u32 {
            let id = UnitId(200 + i);
            let cell = GridPos::new(
                north_gate.x - 2 + (i as i32 % 3),
                north_gate.y + 15 + (i as i32 / 3),
            );
            entities.push(spawn_unit(
                &mut world,
                id,
                TeamId(1),
                map.cell_center(cell),
                UnitKind::Guard,
                6.0,
            ));
            ids.push(id);
        }
        let cmd = if use_attack_move {
            PlayerCommand::Units(UnitCommand {
                issuer: TeamId(1),
                units: ids.clone(),
                kind: UnitCommandKind::AttackMove {
                    target: map.cell_center(north_gate),
                },
            })
        } else {
            move_command(TeamId(1), ids.clone(), map.cell_center(north_gate))
        };
        let outcome = apply_player_command(&mut world, &mut map, cmd);
        assert_eq!(outcome.accepted_units.len(), 6);
        assert!(outcome.rejected_units.is_empty());

        let mut assigned_goals = Vec::new();
        for entity in &entities {
            let goal = rest_cell(&world, &map, *entity);
            assert_ne!(
                goal, north_gate,
                "soldier must never stop inside Gate opening"
            );
            assert!(
                chebyshev(goal, north_gate) <= 3,
                "assigned goal {goal:?} is not near Gate {north_gate:?}"
            );
            assert!(
                city.contains(goal),
                "soldier ordered onto outer Gate must rest on ring or inside: {goal:?}"
            );
            assert!(map.is_walkable(goal));
            assigned_goals.push(goal);
        }

        // Advance movement until all soldiers arrive.
        for _ in 0..400 {
            step_movement(&mut world, &map, SIM_STEP_SECONDS);
        }
        for (entity, assigned_goal) in entities.iter().zip(assigned_goals) {
            assert!(
                world.get::<MoveOrder>(*entity).is_none(),
                "soldier still has a MoveOrder instead of reaching {assigned_goal:?}"
            );
            let cell = map.world_to_cell(world.get::<SimPosition>(*entity).unwrap().current);
            assert_eq!(
                cell, assigned_goal,
                "arrived cell does not match the assigned goal"
            );
            assert_ne!(cell, north_gate);
            assert!(city.contains(cell), "arrived cell {cell:?} left the city");
        }
    }
}

#[test]
fn crowded_gate_fallback_keeps_orders_and_rally_inside() {
    let [north, _, west, _] = crate::fixture::starting_wall_gates();
    for gate in [north, west] {
        let mut map = GridMap::new(160, 120);
        let mut world = World::new();
        let cell = |depth, offset| {
            if gate == north {
                GridPos::new(gate.x + offset, gate.y + depth)
            } else {
                GridPos::new(gate.x + depth, gate.y + offset)
            }
        };
        // Every inside goal within the spacing radius borders the stationary Guard.
        map.set_blocked_rect(cell(0, -12), cell(12, 12));
        map.set_blocked(gate, false);
        assert!(map.set_gate(gate));
        for depth in 1..=2 {
            for offset in -1..=1 {
                map.set_blocked(cell(depth, offset), false);
            }
        }
        let mut guard = |id, pos| {
            spawn_unit(
                &mut world,
                UnitId(id),
                TeamId(1),
                map.cell_center(pos),
                UnitKind::Guard,
                6.0,
            )
        };
        guard(1, cell(2, 0));
        let a = guard(2, cell(-4, 0));
        let b = guard(3, cell(-5, 0));
        let c = guard(4, cell(-6, 0));
        let target = map.cell_center(gate);
        for kind in [
            UnitCommandKind::Move { target },
            UnitCommandKind::AttackMove { target },
        ] {
            let result = apply_player_command(
                &mut world,
                &mut map,
                PlayerCommand::Units(UnitCommand {
                    issuer: TeamId(1),
                    units: vec![UnitId(2), UnitId(3)],
                    kind,
                }),
            );
            assert_eq!(result.accepted_units, [UnitId(2), UnitId(3)]);
            for entity in [a, b] {
                assert!(starting_wall_interior().contains(rest_cell(&world, &map, entity)));
            }
        }
        let goal = assign_rally_move_toward(&mut world, &map, c, cell(-6, 0), gate).unwrap();
        assert!(starting_wall_interior().contains(goal));
    }
}

#[test]
fn wall_refused_for_soldiers_and_gate_refused_for_workers() {
    let fixture = crate::fixture::MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    crate::fixture::seed_survival(&mut world, &mut map, &fixture);
    let north_gate = crate::fixture::starting_wall_gates()[0];
    let wall_cell = GridPos::new(north_gate.x + 1, north_gate.y);
    assert!(!map.is_walkable(wall_cell) && !map.is_gate(wall_cell));

    spawn_unit(
        &mut world,
        UnitId(100),
        TeamId(1),
        map.cell_center(GridPos::new(north_gate.x, north_gate.y + 8)),
        UnitKind::Guard,
        6.0,
    );
    spawn_unit(
        &mut world,
        UnitId(101),
        TeamId(1),
        map.cell_center(GridPos::new(north_gate.x + 1, north_gate.y + 8)),
        UnitKind::Worker,
        6.0,
    );

    let wall_pos = map.cell_center(wall_cell);
    let gate_pos = map.cell_center(north_gate);
    let wall_move = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(100)], wall_pos),
    );
    assert_eq!(
        wall_move.rejected_units,
        vec![(UnitId(100), RejectReason::Unreachable)]
    );

    let wall_attack_move = apply_player_command(
        &mut world,
        &mut map,
        attack_move(TeamId(1), UnitId(100), wall_pos),
    );
    assert_eq!(
        wall_attack_move.rejected_units,
        vec![(UnitId(100), RejectReason::Unreachable)]
    );

    let worker_gate = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(101)], gate_pos),
    );
    assert_eq!(
        worker_gate.rejected_units,
        vec![(UnitId(101), RejectReason::Unreachable)]
    );
}

#[test]
fn walking_past_soldier_does_not_push_resting_cell_away() {
    let mut world = World::new();
    let mut map = GridMap::new(32, 32);
    let passer = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        map.cell_center(GridPos::new(10, 10)),
        UnitKind::Guard,
        6.0,
    );
    world
        .entity_mut(passer)
        .insert(test_order(&map, map.cell_center(GridPos::new(25, 10))));

    let arrived = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        map.cell_center(GridPos::new(2, 2)),
        UnitKind::Guard,
        6.0,
    );
    // (11, 10) is adjacent to passer's current cell (10, 10) — only 1 cell away —
    // but far from passer's resting goal (25, 10). Must be accepted exactly!
    let target = map.cell_center(GridPos::new(11, 10));
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(2)], target),
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(2)]);
    assert_eq!(rest_cell(&world, &map, arrived), GridPos::new(11, 10));
}

#[test]
fn two_guards_attacking_same_enemy_both_reach_and_strike() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    let g1 = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        map.cell_center(GridPos::new(4, 10)),
        UnitKind::Guard,
        6.0,
    );
    let g2 = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        map.cell_center(GridPos::new(4, 11)),
        UnitKind::Guard,
        6.0,
    );
    let enemy = spawn_unit(
        &mut world,
        UnitId(3),
        TeamId(2),
        map.cell_center(GridPos::new(12, 10)),
        UnitKind::Swarmer,
        0.0,
    );
    world.entity_mut(enemy).insert(Health {
        current: 500,
        max: 500,
    });
    // Wall off all perimeter cells except two adjacent ones so 2-cell spacing would fail if used.
    let target_cell = GridPos::new(12, 10);
    for slot in Footprint::new(target_cell, 1, 1).perimeter_cells() {
        if slot != GridPos::new(11, 10) && slot != GridPos::new(11, 11) {
            map.set_blocked(slot, true);
        }
    }
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Attack {
            issuer: TeamId(1),
            units: vec![UnitId(1), UnitId(2)],
            target: CombatTarget::Unit(UnitId(3)),
        },
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(1), UnitId(2)]);
    for _ in 0..100 {
        crate::combat::step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
    }
    let pos1 = map.world_to_cell(world.get::<SimPosition>(g1).unwrap().current);
    let pos2 = map.world_to_cell(world.get::<SimPosition>(g2).unwrap().current);
    assert!(
        chebyshev(pos1, target_cell) <= 1,
        "guard 1 stuck at {pos1:?}"
    );
    assert!(
        chebyshev(pos2, target_cell) <= 1,
        "guard 2 stuck at {pos2:?}"
    );
    assert!(
        world.get::<Health>(enemy).unwrap().current < 500,
        "enemy must take damage from pursuing Guards"
    );
}

#[test]
fn thirty_soldiers_move_behind_full_barrier_rejects_preserving_orders_with_bounded_searches() {
    let mut world = World::new();
    let mut map = GridMap::new(64, 64);
    // Full horizontal barrier at y = 20 splits the map. Behind it (y = 21..=63)
    // has far more than 120 free cells. Target at (32, 40) has no reachable
    // cell within 12 cells (min y = 28 > 20).
    for x in 0..64 {
        map.set_blocked(GridPos::new(x, 20), true);
    }
    let mut ids = Vec::new();
    let mut entities = Vec::new();
    for i in 0..30_u32 {
        let id = UnitId(i + 1);
        let cell = GridPos::new(5 + (i as i32 % 10), 5 + (i as i32 / 10));
        let entity = spawn_unit(
            &mut world,
            id,
            TeamId(1),
            map.cell_center(cell),
            UnitKind::Guard,
            6.0,
        );
        let prior = test_order(&map, map.cell_center(GridPos::new(20 + (i as i32 % 5), 10)));
        world.entity_mut(entity).insert(prior);
        entities.push((entity, GridPos::new(20 + (i as i32 % 5), 10)));
        ids.push(id);
    }

    let before_calls = map.path_call_count();
    let target = map.cell_center(GridPos::new(32, 40));
    let outcome = apply_player_command(&mut world, &mut map, move_command(TeamId(1), ids, target));
    let calls = map.path_call_count() - before_calls;

    assert!(outcome.accepted_units.is_empty());
    assert_eq!(outcome.rejected_units.len(), 30);
    for (_, reason) in &outcome.rejected_units {
        assert_eq!(*reason, RejectReason::Unreachable);
    }
    for (entity, expected_goal) in entities {
        assert_eq!(
            world.get::<MoveOrder>(entity).map(|order| order.goal),
            Some(expected_goal),
            "rejected soldier must keep its prior order"
        );
    }
    assert!(
        calls <= 4,
        "shared ReachabilityCache must keep 30-soldier barrier reject at O(1) searches, got {calls}"
    );
}

#[test]
fn soldier_batch_caches_an_isolated_slot_near_a_reachable_target() {
    let mut world = World::new();
    let mut map = GridMap::new(256, 192);
    let isolated = GridPos::new(124, 92);
    for cell in [
        GridPos::new(isolated.x - 1, isolated.y),
        GridPos::new(isolated.x + 1, isolated.y),
        GridPos::new(isolated.x, isolated.y - 1),
        GridPos::new(isolated.x, isolated.y + 1),
    ] {
        map.set_blocked(cell, true);
    }
    let mut ids = Vec::new();
    let mut entities = Vec::new();
    for i in 0..30_u32 {
        let id = UnitId(i + 1);
        let cell = GridPos::new(100 + (i as i32 % 10), 90 + (i as i32 / 10));
        entities.push(spawn_unit(
            &mut world,
            id,
            TeamId(1),
            map.cell_center(cell),
            UnitKind::Guard,
            6.0,
        ));
        ids.push(id);
    }

    let target = map.cell_center(GridPos::new(128, 96));
    let before_nodes = map.path_node_count();
    let outcome = apply_player_command(&mut world, &mut map, move_command(TeamId(1), ids, target));
    let nodes = map.path_node_count() - before_nodes;

    assert_eq!(outcome.accepted_units.len(), 30);
    assert!(outcome.rejected_units.is_empty());
    let cells: Vec<GridPos> = entities
        .iter()
        .map(|entity| rest_cell(&world, &map, *entity))
        .collect();
    assert!(!cells.contains(&isolated));
    assert_all_spaced_two_cells(&cells, "reachable target beside an isolated slot");
    assert!(
        nodes < 75_000,
        "one isolated slot must not repeat a full-map failure for every soldier: {nodes} nodes"
    );
}

#[test]
fn tight_pocket_falls_back_without_refusing_any_soldier() {
    let mut world = World::new();
    let mut map = GridMap::new(16, 16);
    // Walkable 3x3 pocket at x=6..=8, y=6..=8 (9 cells; only 4 can be 2-apart).
    for y in 0..16 {
        for x in 0..16 {
            if !(6..=8).contains(&x) || !(6..=8).contains(&y) {
                map.set_blocked(GridPos::new(x, y), true);
            }
        }
    }
    let mut ids = Vec::new();
    let mut entities = Vec::new();
    for i in 0..6_u32 {
        let id = UnitId(i + 1);
        let cell = GridPos::new(6 + (i as i32 % 3), 6 + (i as i32 / 3));
        entities.push(spawn_unit(
            &mut world,
            id,
            TeamId(1),
            map.cell_center(cell),
            UnitKind::Guard,
            6.0,
        ));
        ids.push(id);
    }
    let target = map.cell_center(GridPos::new(7, 7));
    let outcome = apply_player_command(&mut world, &mut map, move_command(TeamId(1), ids, target));
    assert_eq!(outcome.accepted_units.len(), 6);
    assert!(outcome.rejected_units.is_empty());
    let goals: HashSet<GridPos> = entities
        .iter()
        .map(|entity| rest_cell(&world, &map, *entity))
        .collect();
    assert_eq!(
        goals.len(),
        6,
        "fallback must keep all 6 soldiers on distinct cells"
    );
}

#[test]
fn mixed_move_group_keeps_soldiers_spaced_and_workers_one_cell_apart() {
    let mut world = World::new();
    let mut map = GridMap::new(32, 32);
    let s1 = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        map.cell_center(GridPos::new(2, 2)),
        UnitKind::Guard,
        6.0,
    );
    let s2 = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(1),
        map.cell_center(GridPos::new(2, 4)),
        UnitKind::Rifleman,
        6.0,
    );
    let w1 = spawn_unit(
        &mut world,
        UnitId(3),
        TeamId(1),
        map.cell_center(GridPos::new(4, 2)),
        UnitKind::Worker,
        6.0,
    );
    let w2 = spawn_unit(
        &mut world,
        UnitId(4),
        TeamId(1),
        map.cell_center(GridPos::new(4, 4)),
        UnitKind::Worker,
        6.0,
    );
    let target = map.cell_center(GridPos::new(16, 16));
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(
            TeamId(1),
            vec![UnitId(1), UnitId(2), UnitId(3), UnitId(4)],
            target,
        ),
    );
    assert_eq!(outcome.accepted_units.len(), 4);
    let sc1 = rest_cell(&world, &map, s1);
    let sc2 = rest_cell(&world, &map, s2);
    let wc1 = rest_cell(&world, &map, w1);
    let wc2 = rest_cell(&world, &map, w2);
    assert!(
        chebyshev(sc1, sc2) >= 2,
        "soldiers in mixed group stay 2 apart: {sc1:?} vs {sc2:?}"
    );
    assert!(
        chebyshev(wc1, wc2) == 1,
        "workers in mixed group keep 1-cell spacing: {wc1:?} vs {wc2:?}"
    );
}

#[test]
fn rally_target_on_spawn_cell_keeps_the_exact_cell() {
    let mut world = World::new();
    let map = GridMap::new(16, 16);
    let cell = GridPos::new(9, 9);
    let soldier = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        map.cell_center(cell),
        UnitKind::Guard,
        6.0,
    );

    let goal = assign_rally_move_toward(&mut world, &map, soldier, cell, cell);

    assert_eq!(goal, Some(cell));
}

#[test]
fn rejected_soldiers_old_resting_cells_still_space_batch_goals() {
    for use_attack_move in [false, true] {
        let mut world = World::new();
        let mut map = GridMap::new(64, 64);
        let a = spawn_unit(
            &mut world,
            UnitId(1),
            TeamId(1),
            map.cell_center(GridPos::new(30, 40)),
            UnitKind::Guard,
            6.0,
        );
        let b = spawn_unit(
            &mut world,
            UnitId(2),
            TeamId(1),
            map.cell_center(GridPos::new(6, 6)),
            UnitKind::Guard,
            6.0,
        );
        let preserved_goal = GridPos::new(33, 40);
        world
            .entity_mut(b)
            .insert(test_order(&map, map.cell_center(preserved_goal)));
        for x in 0..64 {
            map.set_blocked(GridPos::new(x, 20), true);
        }

        let target = map.cell_center(GridPos::new(32, 40));
        let kind = if use_attack_move {
            UnitCommandKind::AttackMove { target }
        } else {
            UnitCommandKind::Move { target }
        };
        let outcome = apply_player_command(
            &mut world,
            &mut map,
            PlayerCommand::Units(UnitCommand {
                issuer: TeamId(1),
                units: vec![UnitId(1), UnitId(2)],
                kind,
            }),
        );

        assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
        assert_eq!(
            outcome.rejected_units,
            vec![(UnitId(2), RejectReason::Unreachable)]
        );
        assert_eq!(rest_cell(&world, &map, b), preserved_goal);
        let accepted_rest = rest_cell(&world, &map, a);
        assert!(
            chebyshev(accepted_rest, preserved_goal) >= 2,
            "accepted resting cell stays spaced from a rejected soldier's preserved goal: {accepted_rest:?} vs {preserved_goal:?}"
        );
    }
}

fn destroy_building_at_cell(world: &mut World, map: &mut GridMap, cell: GridPos) {
    let entity = world
        .resource::<BuildingIndex>()
        .iter()
        .find_map(|(_, entity)| {
            world
                .get::<Footprint>(*entity)
                .is_some_and(|footprint| footprint.anchor == cell)
                .then_some(*entity)
        })
        .unwrap_or_else(|| panic!("no building at {cell:?}"));
    destroy_building(world, map, entity);
}

fn survival_world_with_lost_gate() -> (World, GridMap, GridPos) {
    let fixture = crate::fixture::MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    crate::fixture::seed_survival(&mut world, &mut map, &fixture);
    let gate = crate::fixture::starting_wall_gates()[0];
    destroy_building_at_cell(&mut world, &mut map, gate);
    assert!(map.is_walkable(gate));
    assert!(world.resource::<LostGates>().0.contains(&gate));
    (world, map, gate)
}

#[test]
fn soldiers_ordered_to_lost_gate_rest_beside_opening() {
    for use_attack_move in [false, true] {
        let (mut world, mut map, gate) = survival_world_with_lost_gate();
        let start = GridPos::new(gate.x, gate.y + 8);
        let soldier = spawn_unit(
            &mut world,
            UnitId(200),
            TeamId(1),
            map.cell_center(start),
            UnitKind::Guard,
            6.0,
        );
        let target = map.cell_center(gate);
        let kind = if use_attack_move {
            UnitCommandKind::AttackMove { target }
        } else {
            UnitCommandKind::Move { target }
        };
        let outcome = apply_player_command(
            &mut world,
            &mut map,
            PlayerCommand::Units(UnitCommand {
                issuer: TeamId(1),
                units: vec![UnitId(200)],
                kind,
            }),
        );

        assert_eq!(outcome.accepted_units, vec![UnitId(200)]);
        let goal = rest_cell(&world, &map, soldier);
        assert_ne!(goal, gate, "soldier must not rest in the lost Gate opening");
        assert!(map.is_walkable(goal));
        assert!(starting_city_area().contains(goal));
    }

    let (mut world, map, gate) = survival_world_with_lost_gate();
    let start = GridPos::new(gate.x, gate.y + 8);
    let soldier = spawn_unit(
        &mut world,
        UnitId(200),
        TeamId(1),
        map.cell_center(start),
        UnitKind::Guard,
        6.0,
    );
    let goal = assign_rally_move_toward(&mut world, &map, soldier, start, gate)
        .expect("rally onto a lost Gate must find a cell beside the opening");
    assert_ne!(
        goal, gate,
        "rallied soldier must not rest in the lost Gate opening"
    );
    assert!(map.is_walkable(goal));
    assert!(starting_city_area().contains(goal));
}

#[test]
fn lost_gate_cell_is_not_a_fallback_resting_cell() {
    let mut world = World::new();
    let mut map = GridMap::new(24, 24);
    let gate = GridPos::new(11, 11);
    for y in 9..=13 {
        for x in 9..=13 {
            if !(10..=12).contains(&x) || !(10..=12).contains(&y) {
                map.set_blocked(GridPos::new(x, y), true);
            }
        }
    }
    world.insert_resource(LostGates(vec![gate]));
    for (id, cell) in [
        (UnitId(200), GridPos::new(11, 10)),
        (UnitId(201), GridPos::new(11, 12)),
    ] {
        spawn_unit(
            &mut world,
            id,
            TeamId(1),
            map.cell_center(cell),
            UnitKind::Guard,
            6.0,
        );
    }
    let moving = spawn_unit(
        &mut world,
        UnitId(202),
        TeamId(1),
        map.cell_center(gate),
        UnitKind::Guard,
        6.0,
    );

    let target = map.cell_center(gate);
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        move_command(TeamId(1), vec![UnitId(202)], target),
    );

    assert_eq!(outcome.accepted_units, vec![UnitId(202)]);
    assert_ne!(
        rest_cell(&world, &map, moving),
        gate,
        "fallback spacing must not use the lost Gate opening"
    );
}

#[test]
fn soldier_batch_targeting_sealed_pocket_tries_spaced_cells_before_rejecting() {
    for use_attack_move in [false, true] {
        let mut world = World::new();
        let mut map = GridMap::new(24, 24);
        for y in 9..=13 {
            for x in 9..=13 {
                if !(10..=12).contains(&x) || !(10..=12).contains(&y) {
                    map.set_blocked(GridPos::new(x, y), true);
                }
            }
        }
        let target_cell = GridPos::new(11, 11);
        let ids = vec![UnitId(1), UnitId(2)];
        let mut entities = Vec::new();
        for (i, id) in ids.iter().enumerate() {
            entities.push(spawn_unit(
                &mut world,
                *id,
                TeamId(1),
                map.cell_center(GridPos::new(4, 4 + i as i32)),
                UnitKind::Guard,
                6.0,
            ));
        }
        let target = map.cell_center(target_cell);
        let kind = if use_attack_move {
            UnitCommandKind::AttackMove { target }
        } else {
            UnitCommandKind::Move { target }
        };
        let outcome = apply_player_command(
            &mut world,
            &mut map,
            PlayerCommand::Units(UnitCommand {
                issuer: TeamId(1),
                units: ids.clone(),
                kind,
            }),
        );

        assert_eq!(
            outcome.accepted_units, ids,
            "batch must use the same spaced search a lone soldier gets"
        );
        assert!(outcome.rejected_units.is_empty());
        let cells: Vec<GridPos> = entities
            .iter()
            .map(|entity| rest_cell(&world, &map, *entity))
            .collect();
        assert_all_spaced_two_cells(&cells, "sealed-pocket soldier batch");
    }
}
