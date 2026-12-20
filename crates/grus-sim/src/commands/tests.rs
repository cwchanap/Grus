use bevy::prelude::World;

use super::*;
use crate::combat::CombatOrder;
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
    // yet can never be reached; the flood must run to exhaustion and the
    // first reachable candidate in destination order — (12,10) — wins
    // through the component membership map, with exactly one canonical
    // A* for the chosen slot.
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
        3,
        "head A* + one bounded flood + one canonical A* — no per-slot probes"
    );
}

#[test]
fn attack_move_prefers_candidate_order_over_flood_distance() {
    // From (22,2) the flood reaches (12,10) before (10,10), but destination
    // order still picks (10,10) — reachability probing must not become
    // nearest-first selection.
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
    // own cell is enclosed so both teams must take the flood path.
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
fn attack_move_accepts_a_candidate_on_the_unit_cell_without_a_flood() {
    // The unit already stands on the first ring candidate: the flood's stop
    // predicate fires on the seed pop, and the canonical probe accepts the
    // cell with an empty route.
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
    // 24x24 component); a full-component flood would add ~570 more nodes.
    // The seed-pop stop keeps the flood at ~1 expansion, so the total
    // stays far below what reachable_from would cost here.
    assert!(
        nodes < 800,
        "own-cell accept must not pay a component flood: {nodes} nodes"
    );
}
