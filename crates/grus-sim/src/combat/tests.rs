use std::num::NonZeroU32;

use bevy::math::Vec2;
use bevy::prelude::World;

use super::*;
use crate::buildings::{Building, BuildingIndex, ConstructionState, spawn_completed_building};
use crate::catalog::{
    BuildingKind, MIN_SURFACE_EFFICIENCY, ResourceKind, UnitKind, building_spec, unit_spec,
};
use crate::commands::{
    CommandResult, PlayerCommand, RejectReason, UnitCommand, UnitCommandKind, apply_player_command,
    spawn_unit,
};
use crate::economy::{
    Carry, Dropoff, GatherProgress, LastRouteReject, ResourceStockpile, TeamEconomy, WorkerTask,
};
use crate::fixture::{MapFixture, clear_match_world, seed_skirmish};
use crate::heat::{HeatState, step_heat, surface_efficiency};
use crate::ids::{BuildingId, IdAllocator, ResourceId, TeamId, UnitId};
use crate::movement::{SIM_STEP_SECONDS, SimPosition, step_movement};
use crate::production::ProductionQueue;
use crate::session::{MatchPhase, MatchSession};
use crate::visibility::{VisibilityMap, refresh_visibility};

fn open_map() -> GridMap {
    GridMap::new(32, 64)
}

fn spawn_combatant(
    world: &mut World,
    id: UnitId,
    team: TeamId,
    position: Vec2,
    kind: UnitKind,
) -> Entity {
    spawn_unit(world, id, team, position, kind, unit_spec(kind).speed)
}

fn issue(world: &mut World, map: &mut GridMap, command: PlayerCommand) -> CommandResult {
    apply_player_command(world, map, command)
}

fn attack_command(issuer: TeamId, units: &[UnitId], target: CombatTarget) -> PlayerCommand {
    PlayerCommand::Attack {
        issuer,
        units: units.to_vec(),
        target,
    }
}

fn attack_move_command(issuer: TeamId, units: &[UnitId], target: Vec2) -> PlayerCommand {
    PlayerCommand::Units(UnitCommand {
        issuer,
        units: units.to_vec(),
        kind: UnitCommandKind::AttackMove { target },
    })
}

fn set_team_one_crystals(world: &mut World, crystals: u32) {
    let mut economy = TeamEconomy::default();
    economy.insert_team(
        TeamId(1),
        ResourceStockpile {
            crystals,
            ..ResourceStockpile::default()
        },
    );
    world.insert_resource(economy);
}

fn team_one_crystals(world: &World) -> u32 {
    world.resource::<TeamEconomy>().0[&TeamId(1)]
        .stockpile
        .crystals
}

fn spawn_building(
    world: &mut World,
    map: &mut GridMap,
    id: BuildingId,
    team: TeamId,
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
                team,
                kind,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete: true,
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
    if building_spec(kind).combat.is_some() {
        world.entity_mut(entity).insert(AttackCooldown::default());
    }
    entity
}

fn events(world: &World) -> &[CombatEvent] {
    &world.resource::<CombatEvents>().0
}

/// Opts the world into runtime fog: inserts the visibility map and stamps
/// the initial reveal from every live unit. Fog tests re-run
/// `refresh_visibility` after teleports, exactly like the runtime step.
fn reveal(world: &mut World, map: &GridMap) {
    world.insert_resource(VisibilityMap::default());
    refresh_visibility(world, map);
}

/// The `AttackMove` order's current target, if any.
fn attack_move_target(order: Option<&CombatOrder>) -> Option<CombatTarget> {
    match order {
        Some(CombatOrder::AttackMove { target, .. }) => *target,
        _ => None,
    }
}

#[test]
fn melee_attacker_in_range_hits_without_pathing() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    let defender = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(6.5, 5.5),
        UnitKind::Guard,
    );

    let outcome = issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    assert_eq!(world.get::<Health>(defender).unwrap().current, 90);
    assert_eq!(
        world.get::<AttackCooldown>(attacker).unwrap().0,
        1.0,
        "the catalogue cooldown is installed on strike"
    );
    assert!(
        world.get::<MoveOrder>(attacker).is_none(),
        "an in-range attacker never paths"
    );
    let recorded = events(&world);
    assert_eq!(recorded.len(), 1);
    assert_eq!(
        recorded[0],
        CombatEvent {
            attacker: CombatTarget::Unit(UnitId(1)),
            target: CombatTarget::Unit(UnitId(2)),
            damage: 10,
            position: Vec2::new(6.5, 5.5),
            ranged: false,
            killed: false,
        }
    );
}

/// The monotonic counter survives the per-tick buffer rewind: each step
/// clears `CombatEvents` for presentation while `CombatEventTotal` keeps
/// counting every strike, so a second reader can diff it for combat
/// activity without consuming the buffer.
#[test]
fn combat_event_total_counts_strikes_across_buffer_rewinds() {
    let mut world = World::new();
    let mut map = open_map();
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(6.5, 5.5),
        UnitKind::Guard,
    );
    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(world.resource::<CombatEventTotal>().0, 1);
    assert_eq!(events(&world).len(), 1);

    // The next tick rewinds the buffer with no new strike; the total holds.
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(events(&world).is_empty());
    assert_eq!(world.resource::<CombatEventTotal>().0, 1);

    // The second strike lands once the catalogue cooldown elapses (~20
    // ticks), taking the total to two.
    for _ in 0..25 {
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    }
    assert_eq!(world.resource::<CombatEventTotal>().0, 2);
}

#[test]
fn melee_attacker_out_of_range_pursues_without_striking() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(4.5, 5.5),
        UnitKind::Guard,
    );
    let defender = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(8.5, 5.5),
        UnitKind::Guard,
    );

    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    assert!(events(&world).is_empty(), "out of range means no hit");
    assert_eq!(world.get::<Health>(defender).unwrap().current, 100);
    let order = world.get::<MoveOrder>(attacker).expect("pursuit route");
    assert_eq!(order.goal, GridPos::new(7, 4), "pursues the target's cell");
}

#[test]
fn rifleman_strikes_at_ranged_range_without_moving() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Rifleman,
    );
    let defender = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(10.5, 5.5),
        UnitKind::Guard,
    );

    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    // Rifleman base 8; Guard is not its counter target.
    assert_eq!(world.get::<Health>(defender).unwrap().current, 92);
    assert!(world.get::<MoveOrder>(attacker).is_none());
    let recorded = events(&world);
    assert_eq!(recorded.len(), 1);
    assert!(recorded[0].ranged, "rifleman hits are ranged");
    assert_eq!(recorded[0].damage, 8);
}

#[test]
fn strikes_skip_counter_bonus_for_nonmatching_kinds() {
    let mut world = World::new();
    let mut map = open_map();
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    let rifleman = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(6.5, 5.5),
        UnitKind::Rifleman,
    );

    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    // Guard base 10; Rifleman is not its counter target.
    assert_eq!(world.get::<Health>(rifleman).unwrap().current, 60);
    assert_eq!(events(&world)[0].damage, 10);
}

#[test]
fn team_one_crystal_rewards_arrive_once_on_alien_kills_and_accumulate() {
    let mut world = World::new();
    let mut map = open_map();
    set_team_one_crystals(&mut world, 7);
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    let swarmer = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(6.5, 5.5),
        UnitKind::Swarmer,
    );
    world.get_mut::<Health>(swarmer).unwrap().current = 20;
    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(world.get::<Health>(swarmer).unwrap().current, 5);
    assert!(!events(&world)[0].killed);
    assert_eq!(team_one_crystals(&world), 7, "living aliens do not pay out");

    for _ in 0..25 {
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
        if world.resource::<UnitIndex>().entity(UnitId(2)).is_none() {
            break;
        }
    }
    assert!(
        world.resource::<UnitIndex>().entity(UnitId(2)).is_none(),
        "the follow-up strike kills the swarmer"
    );
    assert!(events(&world)[0].killed);
    assert_eq!(team_one_crystals(&world), 8);

    // The next combat tick clears the presentation buffer without reversing
    // the kill-boundary stockpile credit.
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(events(&world).is_empty());
    assert_eq!(team_one_crystals(&world), 8);

    let rifleman = spawn_combatant(
        &mut world,
        UnitId(3),
        TeamId(1),
        Vec2::new(5.5, 8.5),
        UnitKind::Rifleman,
    );
    let spitter = spawn_combatant(
        &mut world,
        UnitId(4),
        TeamId(2),
        Vec2::new(6.5, 8.5),
        UnitKind::Spitter,
    );
    world.get_mut::<Health>(spitter).unwrap().current = 12;
    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(3)], CombatTarget::Unit(UnitId(4))),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(world.get::<Health>(spitter).is_none());
    assert!(events(&world)[0].killed);
    assert_eq!(team_one_crystals(&world), 10, "alien rewards accumulate");

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(team_one_crystals(&world), 10, "one kill pays once");
    assert!(world.get::<Unit>(rifleman).is_some());
}

#[test]
fn seeded_skirmish_credits_crystal_reward_to_existing_team_one_stockpile() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);

    let stockpile_before = world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile;
    let (attacker_id, alien_id) = {
        let mut ids = world.resource_mut::<IdAllocator>();
        (ids.allocate_unit(), ids.allocate_unit())
    };
    let attacker = spawn_unit(
        &mut world,
        attacker_id,
        TeamId(1),
        map.cell_center(GridPos::new(2, 2)),
        UnitKind::Guard,
        unit_spec(UnitKind::Guard).speed,
    );
    let alien = spawn_unit(
        &mut world,
        alien_id,
        TeamId(2),
        map.cell_center(GridPos::new(3, 2)),
        UnitKind::Brute,
        unit_spec(UnitKind::Brute).speed,
    );
    world.get_mut::<Health>(alien).unwrap().current = 1;
    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[attacker_id], CombatTarget::Unit(alien_id)),
    );

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    assert!(world.get::<Unit>(alien).is_none());
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile,
        ResourceStockpile {
            crystals: stockpile_before.crystals + 5,
            ..stockpile_before
        }
    );
    assert!(world.get::<Unit>(attacker).is_some());
}

#[test]
fn crystal_rewards_require_a_team_one_killer_and_team_two_alien_victim() {
    let mut world = World::new();
    let mut map = open_map();
    set_team_one_crystals(&mut world, 11);
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    let worker = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(6.5, 5.5),
        UnitKind::Worker,
    );
    world.get_mut::<Health>(worker).unwrap().current = 10;
    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(world.get::<Unit>(worker).is_none());
    assert_eq!(team_one_crystals(&world), 11, "human kills pay nothing");

    let mut world = World::new();
    let mut map = open_map();
    set_team_one_crystals(&mut world, 11);
    let guard = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(6.5, 5.5),
        UnitKind::Swarmer,
    );
    world.get_mut::<Health>(guard).unwrap().current = 6;
    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(2), &[UnitId(2)], CombatTarget::Unit(UnitId(1))),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(world.get::<Unit>(guard).is_none());
    assert_eq!(
        team_one_crystals(&world),
        11,
        "alien attacks do not pay Team 1"
    );
}

#[test]
fn human_counter_damage_only_applies_to_catalogued_alien_matchups() {
    for (attacker_kind, target_kind, expected_damage) in [
        (UnitKind::Guard, UnitKind::Swarmer, 15),
        (UnitKind::Guard, UnitKind::Spitter, 10),
        (UnitKind::Rifleman, UnitKind::Spitter, 12),
        (UnitKind::Rifleman, UnitKind::Swarmer, 8),
    ] {
        let mut world = World::new();
        let mut map = open_map();
        spawn_combatant(
            &mut world,
            UnitId(1),
            TeamId(1),
            Vec2::new(5.5, 5.5),
            attacker_kind,
        );
        let target = spawn_combatant(
            &mut world,
            UnitId(2),
            TeamId(2),
            Vec2::new(6.5, 5.5),
            target_kind,
        );
        let health_before = world.get::<Health>(target).unwrap().current;
        issue(
            &mut world,
            &mut map,
            attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
        );
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

        assert_eq!(events(&world)[0].damage, expected_damage);
        assert_eq!(
            world.get::<Health>(target).unwrap().current,
            health_before - expected_damage
        );
    }
}

#[test]
fn cooldown_gates_repeat_strikes_until_elapsed() {
    let mut world = World::new();
    let mut map = open_map();
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    let defender = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(6.5, 5.5),
        UnitKind::Guard,
    );

    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(world.get::<Health>(defender).unwrap().current, 90);

    // Events are current-tick-only: the next step is empty and the target is
    // still on cooldown.
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(events(&world).is_empty());
    assert_eq!(world.get::<Health>(defender).unwrap().current, 90);

    let mut restrike_at = None;
    for tick in 1..=40 {
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
        if !events(&world).is_empty() {
            restrike_at = Some(tick);
            break;
        }
    }
    let restrike_at = restrike_at.expect("the cooldown must elapse within ~1s");
    assert!(
        (15..=25).contains(&restrike_at),
        "second strike waits roughly one cooldown, got tick {restrike_at}"
    );
    assert_eq!(world.get::<Health>(defender).unwrap().current, 80);
}

#[test]
fn frozen_ticks_clear_combat_events_so_nothing_replays_after_resume() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    let defender = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(6.5, 5.5),
        UnitKind::Guard,
    );

    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(events(&world).len(), 1, "the Playing tick records its hit");

    // Draining the presentation buffer is bookkeeping, not gameplay: a
    // frozen tick must still clear it, or the last Playing tick's events
    // survive and replay on the first resumed frame.
    world.insert_resource(MatchSession {
        phase: MatchPhase::Paused,
    });
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        events(&world).is_empty(),
        "a frozen tick must drain CombatEvents"
    );

    // Resume replays nothing: frozen ticks never ticked the strike
    // cooldown, so the first Playing tick is still on cooldown.
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        events(&world).is_empty(),
        "resume must not replay stale hits"
    );
    assert_eq!(world.get::<Health>(defender).unwrap().current, 90);
    // The resumed tick ticks the cooldown (one SIM_STEP_SECONDS off) but is
    // still far from ready: no replayed strike.
    assert_eq!(world.get::<AttackCooldown>(attacker).unwrap().0, 0.95);
}

#[test]
fn result_ticks_preserve_the_settle_events_until_the_bridge_drains() {
    let mut world = World::new();
    let mut map = open_map();
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(11.5, 48.5),
        UnitKind::Guard,
    );
    let research_center = spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(2),
        BuildingKind::ResearchCenter,
        GridPos::new(12, 46),
    );
    world.get_mut::<Health>(research_center).unwrap().current = 10;

    issue(
        &mut world,
        &mut map,
        attack_command(
            TeamId(1),
            &[UnitId(1)],
            CombatTarget::Building(BuildingId(1)),
        ),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        matches!(active_phase(&world), MatchPhase::Result(_)),
        "the Research Center kill resolves the match in the same tick"
    );
    assert_eq!(events(&world).len(), 1);
    assert!(events(&world)[0].killed);

    // At high sim speed several fixed ticks run before Godot's next
    // `_process` drain: a frozen Result tick must not erase the settle
    // tick's buffer, or the killing blow never presents.
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        events(&world).len(),
        1,
        "a frozen Result tick must preserve the settle tick's events"
    );
    assert!(events(&world)[0].killed);
}

#[test]
fn killing_blow_atomically_destroys_a_building() {
    let mut world = World::new();
    let mut map = open_map();
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(11.5, 48.5),
        UnitKind::Guard,
    );
    let research_center = spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(2),
        BuildingKind::ResearchCenter,
        GridPos::new(12, 46),
    );

    issue(
        &mut world,
        &mut map,
        attack_command(
            TeamId(1),
            &[UnitId(1)],
            CombatTarget::Building(BuildingId(1)),
        ),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    // Base damage only: buildings never take a counter bonus.
    assert_eq!(
        world.get::<Health>(research_center).unwrap().current,
        building_spec(BuildingKind::ResearchCenter).max_health - 10
    );
    let recorded = events(&world);
    assert_eq!(recorded.len(), 1);
    assert_eq!(recorded[0].target, CombatTarget::Building(BuildingId(1)));
    assert_eq!(recorded[0].damage, 10);
    assert_eq!(recorded[0].position, Vec2::new(12.0, 48.5));
    assert!(!recorded[0].killed);

    // The killing blow runs the atomic destruction transaction. The
    // attacker's cooldown from the first strike is cleared so the blow
    // lands now.
    let attacker = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    world.get_mut::<AttackCooldown>(attacker).unwrap().0 = 0.0;
    world.get_mut::<Health>(research_center).unwrap().current = 10;
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(events(&world)[0].killed);
    assert!(world.get::<Health>(research_center).is_none(), "despawned");
    assert!(
        world
            .resource::<BuildingIndex>()
            .entity(BuildingId(1))
            .is_none(),
        "the stable index entry is removed"
    );
    for cell in Footprint::new(GridPos::new(12, 46), 4, 4).cells() {
        assert!(map.is_walkable(cell), "footprint cell {cell:?} freed");
    }
    assert!(
        !target_eligible(&world, TeamId(1), CombatTarget::Building(BuildingId(1))),
        "the destroyed building leaves through the eligibility seam"
    );

    // The attacker's direct order ends on the vanished target through
    // target_eligible — no global CombatOrder scan.
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(world.get::<CombatOrder>(attacker).is_none());
}

#[test]
fn destroying_a_dropoff_reroutes_the_carrying_worker() {
    let mut world = World::new();
    let mut map = open_map();
    let depot = spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(1),
        BuildingKind::Depot,
        GridPos::new(8, 10),
    );
    world.entity_mut(depot).insert(Dropoff { team: TeamId(1) });
    let backup = spawn_building(
        &mut world,
        &mut map,
        BuildingId(2),
        TeamId(1),
        BuildingKind::Depot,
        GridPos::new(16, 10),
    );
    world.entity_mut(backup).insert(Dropoff { team: TeamId(1) });

    let worker = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(7.5, 10.5),
        UnitKind::Worker,
    );
    world.entity_mut(worker).insert((
        Carry::Holding {
            kind: ResourceKind::Scrap,
            amount: NonZeroU32::new(5).unwrap(),
        },
        GatherProgress::default(),
        WorkerTask::ToDropoff {
            source: ResourceId(1),
            dropoff: BuildingId(1),
            slot: GridPos::new(7, 10),
        },
    ));
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(2),
        Vec2::new(7.5, 9.5),
        UnitKind::Guard,
    );
    world.get_mut::<Health>(depot).unwrap().current = 10;
    issue(
        &mut world,
        &mut map,
        attack_command(
            TeamId(2),
            &[UnitId(1)],
            CombatTarget::Building(BuildingId(1)),
        ),
    );

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    assert!(
        world
            .resource::<BuildingIndex>()
            .entity(BuildingId(1))
            .is_none()
    );
    let task = world.get::<WorkerTask>(worker).cloned().unwrap();
    match task {
        WorkerTask::ToDropoff {
            source,
            dropoff,
            slot,
        } => {
            assert_eq!(source, ResourceId(1), "the task's source is preserved");
            assert_eq!(
                dropoff,
                BuildingId(2),
                "rerouted immediately to the surviving same-team drop-off"
            );
            assert!(
                world
                    .get::<Footprint>(backup)
                    .unwrap()
                    .is_immediately_adjacent(slot),
                "new slot {slot:?} sits on the backup's perimeter"
            );
            let order = world
                .get::<MoveOrder>(worker)
                .expect("a route to the new drop-off");
            assert_eq!(order.goal, slot);
        }
        other => panic!("expected a rerouted ToDropoff, got {other:?}"),
    }
    assert_eq!(
        world.get::<Carry>(worker),
        Some(&Carry::Holding {
            kind: ResourceKind::Scrap,
            amount: NonZeroU32::new(5).unwrap(),
        }),
        "the reroute preserves Carry"
    );
}

#[test]
fn destroying_the_last_reachable_dropoff_idles_the_worker_preserving_carry() {
    let mut world = World::new();
    let mut map = open_map();
    let research_center = spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(1),
        BuildingKind::ResearchCenter,
        GridPos::new(12, 10),
    );
    world
        .entity_mut(research_center)
        .insert(Dropoff { team: TeamId(1) });
    let depot = spawn_building(
        &mut world,
        &mut map,
        BuildingId(2),
        TeamId(1),
        BuildingKind::Depot,
        GridPos::new(24, 10),
    );
    world.entity_mut(depot).insert(Dropoff { team: TeamId(1) });

    let worker = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(4.5, 10.5),
        UnitKind::Worker,
    );
    world.entity_mut(worker).insert((
        Carry::Holding {
            kind: ResourceKind::Scrap,
            amount: NonZeroU32::new(10).unwrap(),
        },
        GatherProgress::default(),
        WorkerTask::ToDropoff {
            source: ResourceId(1),
            dropoff: BuildingId(1),
            slot: GridPos::new(4, 10),
        },
    ));
    // Box the worker in so neither the destroyed drop-off's freed footprint
    // nor the surviving depot is pathable.
    for cell in [
        GridPos::new(3, 9),
        GridPos::new(4, 9),
        GridPos::new(5, 9),
        GridPos::new(3, 10),
        GridPos::new(5, 10),
        GridPos::new(3, 11),
        GridPos::new(4, 11),
        GridPos::new(5, 11),
    ] {
        map.set_blocked(cell, true);
    }
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(2),
        Vec2::new(11.5, 13.5),
        UnitKind::Guard,
    );
    world.get_mut::<Health>(research_center).unwrap().current = 10;
    issue(
        &mut world,
        &mut map,
        attack_command(
            TeamId(2),
            &[UnitId(1)],
            CombatTarget::Building(BuildingId(1)),
        ),
    );

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    assert!(world.get::<MoveOrder>(worker).is_none());
    assert_eq!(
        world.get::<Carry>(worker),
        Some(&Carry::Holding {
            kind: ResourceKind::Scrap,
            amount: NonZeroU32::new(10).unwrap(),
        }),
        "the idle never discards Carry"
    );
    assert_eq!(
        world.resource::<LastRouteReject>().0.get(&TeamId(1)),
        Some(&RejectReason::Unreachable),
        "typed route failure recorded for bridge feedback"
    );
}

#[test]
fn destroying_a_construction_site_cancels_every_tasking_worker() {
    let mut world = World::new();
    let mut map = open_map();
    let site = spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(1),
        BuildingKind::Barracks,
        GridPos::new(12, 10),
    );
    world
        .get_mut::<Building>(site)
        .unwrap()
        .construction
        .complete = false;

    let walker = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(11.5, 10.5),
        UnitKind::Worker,
    );
    world.entity_mut(walker).insert((
        GatherProgress::default(),
        WorkerTask::ToConstruction {
            building: BuildingId(1),
            slot: GridPos::new(11, 10),
            resume: None,
        },
        MoveOrder {
            waypoints: vec![map.cell_center(GridPos::new(11, 10))],
            next: 0,
            goal: GridPos::new(11, 10),
            map_revision: map.revision(),
            last_failed_replan: None,
            confine: None,
        },
    ));
    let builder = spawn_combatant(
        &mut world,
        UnitId(3),
        TeamId(1),
        Vec2::new(11.5, 14.5),
        UnitKind::Worker,
    );
    world.entity_mut(builder).insert((
        GatherProgress::default(),
        WorkerTask::Constructing {
            building: BuildingId(1),
            resume: None,
        },
    ));
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(2),
        Vec2::new(11.5, 9.5),
        UnitKind::Guard,
    );
    world.get_mut::<Health>(site).unwrap().current = 10;
    issue(
        &mut world,
        &mut map,
        attack_command(
            TeamId(2),
            &[UnitId(1)],
            CombatTarget::Building(BuildingId(1)),
        ),
    );

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    assert_eq!(world.get::<WorkerTask>(walker), Some(&WorkerTask::Idle));
    assert!(world.get::<MoveOrder>(walker).is_none());
    assert_eq!(world.get::<WorkerTask>(builder), Some(&WorkerTask::Idle));
    assert!(
        world
            .resource::<BuildingIndex>()
            .entity(BuildingId(1))
            .is_none()
    );
    for cell in Footprint::new(GridPos::new(12, 10), 3, 3).cells() {
        assert!(map.is_walkable(cell), "site cell {cell:?} freed");
    }
}

/// Test fixtures may model task state without the full runtime Unit bundle.
/// Destruction still owns every `WorkerTask` component: a unitless fixture
/// cannot join stable-ID automatic reassignment, but its stale construction
/// or drop-off reference must still be cancelled.
#[test]
fn destroying_a_building_cancels_task_only_fixture_entities() {
    let mut world = World::new();
    let mut map = open_map();
    let site = spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(1),
        BuildingKind::Barracks,
        GridPos::new(12, 10),
    );
    world.entity_mut(site).insert(Dropoff { team: TeamId(1) });
    let construction_fixture = world
        .spawn((
            WorkerTask::ToConstruction {
                building: BuildingId(1),
                slot: GridPos::new(11, 10),
                resume: None,
            },
            MoveOrder {
                waypoints: vec![map.cell_center(GridPos::new(11, 10))],
                next: 0,
                goal: GridPos::new(11, 10),
                map_revision: map.revision(),
                last_failed_replan: None,
                confine: None,
            },
        ))
        .id();
    let dropoff_fixture = world
        .spawn(WorkerTask::ToDropoff {
            source: ResourceId(1),
            dropoff: BuildingId(1),
            slot: GridPos::new(11, 10),
        })
        .id();

    destroy_building(&mut world, &mut map, site);

    for fixture in [construction_fixture, dropoff_fixture] {
        assert_eq!(
            world.get::<WorkerTask>(fixture),
            Some(&WorkerTask::Idle),
            "a unitless fixture's stale task is still cleaned up"
        );
        assert!(world.get::<MoveOrder>(fixture).is_none());
    }
}

#[test]
fn destroying_a_producer_drops_its_queue_without_refund() {
    let mut world = World::new();
    let mut map = open_map();
    let barracks = spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(1),
        BuildingKind::Barracks,
        GridPos::new(12, 10),
    );
    let mut economy = TeamEconomy::default();
    economy.insert_team(
        TeamId(1),
        ResourceStockpile {
            food: 1000,
            scrap: 1000,
            coal: 1000,
            crystals: 0,
        },
    );
    world.insert_resource(economy);
    let result = issue(
        &mut world,
        &mut map,
        PlayerCommand::EnqueueUnit {
            issuer: TeamId(1),
            building: BuildingId(1),
            kind: UnitKind::Guard,
        },
    );
    assert_eq!(result.reject, None, "enqueue accepted");
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile.food,
        940,
        "the charge happened at acceptance"
    );

    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(2),
        Vec2::new(11.5, 9.5),
        UnitKind::Guard,
    );
    world.get_mut::<Health>(barracks).unwrap().current = 10;
    issue(
        &mut world,
        &mut map,
        attack_command(
            TeamId(2),
            &[UnitId(1)],
            CombatTarget::Building(BuildingId(1)),
        ),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    assert!(
        world.get::<ProductionQueue>(barracks).is_none(),
        "the queue disappears with the building"
    );
    assert!(
        world
            .resource::<BuildingIndex>()
            .entity(BuildingId(1))
            .is_none()
    );
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile.food,
        940,
        "destruction refunds nothing"
    );
}

#[test]
fn attack_rejects_missing_friendly_and_dead_targets() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    // A friendly teammate exists for the friendly-fire rejection below.
    spawn_combatant(
        &mut world,
        UnitId(3),
        TeamId(1),
        Vec2::new(6.5, 5.5),
        UnitKind::Guard,
    );
    let dead = spawn_combatant(
        &mut world,
        UnitId(4),
        TeamId(2),
        Vec2::new(7.5, 5.5),
        UnitKind::Guard,
    );
    world.get_mut::<Health>(dead).unwrap().current = 0;

    let missing = issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(9))),
    );
    let enemy_own_team = issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(3))),
    );
    let dead_target = issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(4))),
    );

    assert_eq!(
        missing.rejected_units,
        vec![(UnitId(1), crate::commands::RejectReason::TargetMissing)]
    );
    assert_eq!(
        enemy_own_team.rejected_units,
        vec![(UnitId(1), crate::commands::RejectReason::InvalidTarget)]
    );
    assert_eq!(
        dead_target.rejected_units,
        vec![(UnitId(1), crate::commands::RejectReason::InvalidTarget)]
    );
    assert!(world.get::<CombatOrder>(attacker).is_none());
}

#[test]
fn attack_move_rejects_unreachable_destinations() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    map.set_blocked(GridPos::new(10, 5), true);

    let blocked = issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(10.5, 5.5)),
    );
    let out_of_bounds = issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(500.5, 500.5)),
    );

    assert_eq!(
        blocked.rejected_units,
        vec![(UnitId(1), crate::commands::RejectReason::Unreachable)]
    );
    assert_eq!(
        out_of_bounds.rejected_units,
        vec![(UnitId(1), crate::commands::RejectReason::Unreachable)]
    );
    assert!(world.get::<CombatOrder>(attacker).is_none());
}

#[test]
fn attack_move_rejects_walled_off_destinations_without_disturbing_prior_orders() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    let enemy = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(6.5, 5.5),
        UnitKind::Worker,
    );

    // Prior intent: a direct Attack plus an active route, and no WorkerTask
    // (a cancellation would install `Idle`, so `None` must stay `None`).
    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );
    world.entity_mut(attacker).insert(MoveOrder {
        waypoints: vec![map.cell_center(GridPos::new(6, 5))],
        next: 0,
        goal: GridPos::new(6, 5),
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });
    let order_before = world.get::<CombatOrder>(attacker).cloned().unwrap();
    let route_before = world.get::<MoveOrder>(attacker).cloned().unwrap();
    let worker_before = world.get::<WorkerTask>(attacker).cloned();

    // Wall the attacker in; the destination cell itself stays walkable, so
    // only the reachability probe can tell the two cases apart.
    for cell in [
        GridPos::new(4, 4),
        GridPos::new(5, 4),
        GridPos::new(6, 4),
        GridPos::new(4, 5),
        GridPos::new(6, 5),
        GridPos::new(4, 6),
        GridPos::new(5, 6),
        GridPos::new(6, 6),
    ] {
        map.set_blocked(cell, true);
    }

    let rejected = issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 5.5)),
    );
    assert_eq!(
        rejected.rejected_units,
        vec![(UnitId(1), RejectReason::Unreachable)]
    );
    assert_eq!(
        world.get::<CombatOrder>(attacker).cloned().unwrap(),
        order_before,
        "the prior CombatOrder must survive the rejection"
    );
    assert_eq!(
        world.get::<MoveOrder>(attacker).unwrap().goal,
        route_before.goal,
        "the prior MoveOrder must survive the rejection"
    );
    assert_eq!(
        world.get::<MoveOrder>(attacker).unwrap().waypoints,
        route_before.waypoints,
        "the prior route must survive the rejection"
    );
    assert!(
        world.get::<WorkerTask>(attacker) == worker_before.as_ref(),
        "a rejected AttackMove must not touch the unit's activity"
    );
    assert_eq!(
        world.get::<Health>(enemy).unwrap().current,
        unit_spec(UnitKind::Worker).max_health,
        "the rejected command must not touch the target"
    );

    // Reopen one wall cell: the same destination is reachable and must be
    // accepted, cancelling the prior activity and installing both the order
    // and the opening route.
    map.set_blocked(GridPos::new(5, 4), false);
    let accepted = issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 5.5)),
    );
    assert_eq!(accepted.accepted_units, vec![UnitId(1)]);
    assert_eq!(
        world.get::<CombatOrder>(attacker).cloned(),
        Some(CombatOrder::AttackMove {
            destination: GridPos::new(20, 5),
            target: None,
            last_target_cell: None,
        }),
        "a reachable destination is accepted after the reorder"
    );
    assert_eq!(
        world.get::<MoveOrder>(attacker).unwrap().goal,
        GridPos::new(20, 5)
    );
    assert_eq!(
        world.get::<WorkerTask>(attacker),
        Some(&WorkerTask::Idle),
        "acceptance cancels the prior activity"
    );
}

#[test]
fn attack_move_targets_the_nearest_enemy_within_radius() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(4.5, 12.5),
        UnitKind::Guard,
    );
    spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(7.5, 12.5),
        UnitKind::Worker,
    );
    spawn_combatant(
        &mut world,
        UnitId(3),
        TeamId(2),
        Vec2::new(12.5, 12.5),
        UnitKind::Worker,
    );

    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 12.5)),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    assert_eq!(
        world.get::<CombatOrder>(attacker).cloned(),
        Some(CombatOrder::AttackMove {
            destination: GridPos::new(20, 12),
            target: Some(CombatTarget::Unit(UnitId(2))),
            last_target_cell: Some(GridPos::new(7, 12)),
        }),
        "the nearest enemy in radius is acquired first"
    );
}

#[test]
fn attack_move_tie_breaks_by_lower_stable_id() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(4.5, 12.5),
        UnitKind::Guard,
    );
    spawn_combatant(
        &mut world,
        UnitId(3),
        TeamId(2),
        Vec2::new(8.5, 14.5),
        UnitKind::Worker,
    );
    spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(8.5, 10.5),
        UnitKind::Worker,
    );

    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 12.5)),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    match world.get::<CombatOrder>(attacker) {
        Some(CombatOrder::AttackMove {
            target: Some(CombatTarget::Unit(id)),
            ..
        }) => assert_eq!(
            *id,
            UnitId(2),
            "equidistant ties resolve to the lower stable id"
        ),
        other => panic!("expected an acquired unit target, got {other:?}"),
    }
}

#[test]
fn attack_move_ignores_enemies_beyond_the_radius() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(4.5, 12.5),
        UnitKind::Guard,
    );
    spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(13.5, 12.5),
        UnitKind::Worker,
    );

    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 12.5)),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    assert!(events(&world).is_empty());
    assert_eq!(
        world.get::<CombatOrder>(attacker).cloned(),
        Some(CombatOrder::AttackMove {
            destination: GridPos::new(20, 12),
            target: None,
            last_target_cell: None,
        }),
        "an enemy beyond ATTACK_MOVE_RADIUS is never acquired"
    );
    let order = world
        .get::<MoveOrder>(attacker)
        .expect("resumes destination");
    assert_eq!(order.goal, GridPos::new(20, 12));
}

#[test]
fn attack_move_acquires_buildings() {
    let mut world = World::new();
    let mut map = open_map();
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(16.5, 48.5),
        UnitKind::Guard,
    );
    spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(2),
        BuildingKind::ResearchCenter,
        GridPos::new(12, 46),
    );

    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 52.5)),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    // Already inside attack range of the footprint: strike immediately, on
    // the footprint's closest point — never its center.
    let recorded = events(&world);
    assert_eq!(recorded.len(), 1);
    assert_eq!(recorded[0].target, CombatTarget::Building(BuildingId(1)));
    assert_eq!(recorded[0].position, Vec2::new(16.0, 48.5));
}

#[test]
fn attack_move_diverts_to_an_acquired_stationary_unit() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(4.5, 12.5),
        UnitKind::Guard,
    );
    spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(7.5, 12.5),
        UnitKind::Worker,
    );

    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 12.5)),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    // The destination route is replaced by pursuit the moment the target is
    // acquired — even though the target never moves. The occupied target
    // cell resolves to its nearest free ring slot.
    let order = world
        .get::<MoveOrder>(attacker)
        .expect("pursues the acquired target");
    assert_eq!(
        order.goal,
        GridPos::new(6, 11),
        "diverts from the destination route to engage the stationary enemy"
    );
}

#[test]
fn attack_move_diverts_to_an_acquired_building() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(4.5, 48.5),
        UnitKind::Guard,
    );
    spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(2),
        BuildingKind::ResearchCenter,
        GridPos::new(12, 46),
    );

    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 52.5)),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    let order = world
        .get::<MoveOrder>(attacker)
        .expect("pursues the acquired building");
    assert_eq!(
        order.goal,
        GridPos::new(11, 48),
        "diverts from the destination route to the nearest perimeter slot"
    );

    // The diverted pursuit leg is kept while it is active: a static building
    // never triggers a replan mid-route.
    let paths = map.path_call_count();
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        map.path_call_count(),
        paths,
        "the diverted pursuit leg is reused, not replanned"
    );
    assert_eq!(
        world.get::<MoveOrder>(attacker).unwrap().goal,
        GridPos::new(11, 48)
    );
}

/// An equidistant enemy unit and building tie on distance; the unit bucket
/// sorts first, ahead of the stable-id tiebreak.
#[test]
fn attack_move_tie_prefers_units_over_buildings() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(10.5, 10.5),
        UnitKind::Guard,
    );
    spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(14.0, 10.5),
        UnitKind::Worker,
    );
    // Depot footprint x[14,16] y[10,12]: its closest point to the attacker
    // is (14.0, 10.5) — exactly the enemy unit's distance, 3.5.
    spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(2),
        BuildingKind::Depot,
        GridPos::new(14, 10),
    );

    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 10.5)),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    assert_eq!(
        attack_move_target(world.get::<CombatOrder>(attacker)),
        Some(CombatTarget::Unit(UnitId(2))),
        "an equidistant unit beats a building before the id tiebreak"
    );
}

/// A target destroyed by an earlier attacker in the same step is dead to
/// later attackers' acquisition — the per-tick candidate table re-resolves
/// every struck entry, so a mid-step kill is never re-acquired.
#[test]
fn attack_move_never_acquires_a_target_killed_earlier_in_the_step() {
    let mut world = World::new();
    let mut map = open_map();
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    let defender = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(6.5, 5.5),
        UnitKind::Guard,
    );
    world.get_mut::<Health>(defender).unwrap().current = 10;
    let scavenger = spawn_combatant(
        &mut world,
        UnitId(3),
        TeamId(1),
        Vec2::new(7.5, 5.5),
        UnitKind::Guard,
    );

    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );
    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(3)], Vec2::new(20.5, 5.5)),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    // Unit 1 acts first and destroys unit 2; unit 3 then scans and must see
    // that kill — the dead unit is the only enemy in its radius.
    assert!(world.resource::<UnitIndex>().entity(UnitId(2)).is_none());
    assert_eq!(events(&world).len(), 1, "only the killing blow landed");
    assert!(
        events(&world)[0].killed && events(&world)[0].attacker == CombatTarget::Unit(UnitId(1))
    );
    assert_eq!(
        attack_move_target(world.get::<CombatOrder>(scavenger)),
        None,
        "the just-destroyed unit is never acquired this step"
    );
}

/// The building arm of the mid-step kill rule. A non-Research-Center kill
/// neither settles the match nor stops the step, so later attackers keep
/// scanning — and must see the destroyed depot as dead, not read it from
/// the stale per-tick candidate table.
#[test]
fn attack_move_never_acquires_a_building_destroyed_earlier_in_the_step() {
    let mut world = World::new();
    let mut map = open_map();
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    let depot = spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(2),
        BuildingKind::Depot,
        GridPos::new(6, 5),
    );
    world.get_mut::<Health>(depot).unwrap().current = 1;
    let scavenger = spawn_combatant(
        &mut world,
        UnitId(3),
        TeamId(1),
        Vec2::new(5.5, 9.5),
        UnitKind::Guard,
    );

    issue(
        &mut world,
        &mut map,
        attack_command(
            TeamId(1),
            &[UnitId(1)],
            CombatTarget::Building(BuildingId(1)),
        ),
    );
    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(3)], Vec2::new(20.5, 9.5)),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    // Unit 1 acts first and destroys the depot; unit 3 then scans with the
    // depot the only enemy inside its radius.
    assert!(
        world
            .resource::<BuildingIndex>()
            .entity(BuildingId(1))
            .is_none()
    );
    assert_eq!(events(&world).len(), 1, "only the killing blow landed");
    assert!(
        events(&world)[0].killed && events(&world)[0].attacker == CombatTarget::Unit(UnitId(1))
    );
    assert_eq!(
        attack_move_target(world.get::<CombatOrder>(scavenger)),
        None,
        "the just-destroyed building is never acquired this step"
    );
}

fn run_symmetric_duel(left: UnitKind, right: UnitKind) -> Option<UnitKind> {
    let mut world = World::new();
    let mut map = open_map();
    let left_position = Vec2::new(7.5, 16.5);
    let right_position = Vec2::new(14.5, 16.5);
    spawn_combatant(&mut world, UnitId(1), TeamId(1), left_position, left);
    spawn_combatant(&mut world, UnitId(2), TeamId(2), right_position, right);
    assert!(
        issue(
            &mut world,
            &mut map,
            attack_move_command(TeamId(1), &[UnitId(1)], right_position)
        )
        .rejected_units
        .is_empty()
    );
    assert!(
        issue(
            &mut world,
            &mut map,
            attack_move_command(TeamId(2), &[UnitId(2)], left_position)
        )
        .rejected_units
        .is_empty()
    );

    for _ in 0..2_000 {
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        let left_alive = world.resource::<UnitIndex>().entity(UnitId(1)).is_some();
        let right_alive = world.resource::<UnitIndex>().entity(UnitId(2)).is_some();
        match (left_alive, right_alive) {
            (true, false) => return Some(left),
            (false, true) => return Some(right),
            _ => {}
        }
    }
    None
}

#[test]
fn guard_survives_the_symmetric_rifleman_duel() {
    assert_eq!(
        run_symmetric_duel(UnitKind::Guard, UnitKind::Rifleman),
        Some(UnitKind::Guard)
    );
}

#[test]
fn rifleman_loses_the_symmetric_guard_duel() {
    assert_eq!(
        run_symmetric_duel(UnitKind::Rifleman, UnitKind::Guard),
        Some(UnitKind::Guard)
    );
}

#[test]
fn dead_later_attacker_is_skipped_in_the_same_combat_step() {
    let mut world = World::new();
    let mut map = open_map();
    let left = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    let right = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(6.5, 5.5),
        UnitKind::Guard,
    );
    world.get_mut::<Health>(left).unwrap().current = 10;
    world.get_mut::<Health>(right).unwrap().current = 10;
    assert!(
        issue(
            &mut world,
            &mut map,
            attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2)))
        )
        .accepted_units
            == vec![UnitId(1)]
    );
    assert!(
        issue(
            &mut world,
            &mut map,
            attack_command(TeamId(2), &[UnitId(2)], CombatTarget::Unit(UnitId(1)))
        )
        .accepted_units
            == vec![UnitId(2)]
    );

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    // The lower stable id acts first and atomically destroys the later
    // attacker, which is then skipped instead of acting on a stale entity.
    assert!(world.resource::<UnitIndex>().entity(UnitId(2)).is_none());
    assert!(world.get::<Health>(right).is_none(), "destroyed atomically");
    let recorded = events(&world);
    assert_eq!(recorded.len(), 1, "the dead later attacker never acted");
    assert_eq!(recorded[0].attacker, CombatTarget::Unit(UnitId(1)));
    assert!(recorded[0].killed);
    assert_eq!(
        world.get::<Health>(left).unwrap().current,
        10,
        "the survivor took no damage this step"
    );

    // Next step the survivor's direct order ends on its dead target.
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(world.get::<CombatOrder>(left).is_none());
}

#[test]
fn direct_attack_ends_when_the_target_dies() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    let defender = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(6.5, 5.5),
        UnitKind::Worker,
    );
    world.get_mut::<Health>(defender).unwrap().current = 10;

    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(events(&world)[0].killed);

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        world.get::<CombatOrder>(attacker).is_none(),
        "a direct attack ends on its dead target"
    );
}

/// A visible enemy accepts a direct attack and pursuit begins; once the
/// target leaves vision, the order and its pursuit route both end — through
/// the one `target_eligible` seam, with no second acquisition filter.
#[test]
fn direct_attack_clears_when_the_target_leaves_vision() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    let defender = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(8.5, 5.5),
        UnitKind::Worker,
    );
    reveal(&mut world, &map);

    let outcome = issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );
    assert_eq!(
        outcome.accepted_units,
        vec![UnitId(1)],
        "a visible target accepts the direct attack"
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(world.get::<CombatOrder>(attacker).is_some());
    assert!(
        world.get::<MoveOrder>(attacker).is_some(),
        "pursuit is under way"
    );

    // The target leaves vision (open_map is 32×64; (8, 30) is far outside
    // the attacker's radius-10 reveal): order and pursuit both end.
    world.get_mut::<SimPosition>(defender).unwrap().current = Vec2::new(8.5, 30.5);
    refresh_visibility(&mut world, &map);

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        world.get::<CombatOrder>(attacker).is_none(),
        "a hidden live target ends the direct attack"
    );
    assert!(
        world.get::<MoveOrder>(attacker).is_none(),
        "movement and pursuit stop with the order"
    );
}

/// AttackMove ignores a target it cannot see, keeps walking its ground
/// destination, and reacquires the same enemy once it is visible again.
#[test]
fn attack_move_ignores_a_hidden_target_and_reacquires_on_reveal() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Rifleman,
    );
    let defender = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(12.5, 5.5),
        UnitKind::Worker,
    );
    reveal(&mut world, &map);

    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 5.5)),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        attack_move_target(world.get::<CombatOrder>(attacker)),
        Some(CombatTarget::Unit(UnitId(2))),
        "a visible enemy within the radius is acquired"
    );

    // The enemy leaves vision: cleared, and the ground destination resumes.
    world.get_mut::<SimPosition>(defender).unwrap().current = Vec2::new(12.5, 40.5);
    refresh_visibility(&mut world, &map);
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        attack_move_target(world.get::<CombatOrder>(attacker)),
        None,
        "the hidden target is cleared"
    );
    assert_eq!(
        world.get::<MoveOrder>(attacker).map(|order| order.goal),
        Some(GridPos::new(20, 5)),
        "the ground destination continues"
    );

    // Visible again: the same enemy is reacquired.
    world.get_mut::<SimPosition>(defender).unwrap().current = Vec2::new(12.5, 5.5);
    refresh_visibility(&mut world, &map);
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        attack_move_target(world.get::<CombatOrder>(attacker)),
        Some(CombatTarget::Unit(UnitId(2))),
        "a later visible target is reacquired"
    );
}

/// The unit arm of the same fog gate: AttackMove never acquires an enemy
/// unit it cannot see, even one inside `ATTACK_MOVE_RADIUS`. The existing
/// hidden-unit test moves the enemy outside the radius, so it never reaches
/// the visibility check; a fog map that lags the attacker does.
#[test]
fn attack_move_ignores_an_in_radius_hidden_unit_until_revealed() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(25.5, 25.5),
        UnitKind::Worker,
    );
    reveal(&mut world, &map);
    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 5.5)),
    );

    // Teleport within reach of the enemy without refreshing the fog map.
    world.get_mut::<SimPosition>(attacker).unwrap().current = Vec2::new(21.5, 24.5);
    assert!(!visible_to(&world, TeamId(1), GridPos::new(25, 25)));
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        attack_move_target(world.get::<CombatOrder>(attacker)),
        None,
        "a hidden unit inside the radius is not acquired"
    );

    refresh_visibility(&mut world, &map);
    assert!(visible_to(&world, TeamId(1), GridPos::new(25, 25)));
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        attack_move_target(world.get::<CombatOrder>(attacker)),
        Some(CombatTarget::Unit(UnitId(2))),
        "the revealed unit is acquired"
    );
}

/// AttackMove never acquires an enemy building it cannot see, even one
/// inside `ATTACK_MOVE_RADIUS`. Vision outreaches that radius, so the only
/// way to put a hidden building in reach is a fog map that lags the
/// attacker's position; refreshing the map then reveals and acquires it.
#[test]
fn attack_move_ignores_an_in_radius_hidden_building_until_revealed() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(2),
        BuildingKind::Depot,
        GridPos::new(25, 25),
    );
    reveal(&mut world, &map);
    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 5.5)),
    );

    // Teleport within reach of the depot without refreshing the fog map.
    world.get_mut::<SimPosition>(attacker).unwrap().current = Vec2::new(20.5, 24.5);
    assert!(!visible_to(&world, TeamId(1), GridPos::new(25, 25)));
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        attack_move_target(world.get::<CombatOrder>(attacker)),
        None,
        "a hidden building inside the radius is not acquired"
    );

    refresh_visibility(&mut world, &map);
    assert!(visible_to(&world, TeamId(1), GridPos::new(25, 25)));
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        attack_move_target(world.get::<CombatOrder>(attacker)),
        Some(CombatTarget::Building(BuildingId(1))),
        "the revealed building is acquired"
    );
}

/// Under runtime fog, direct Attack must not become an id-enumeration
/// oracle: a live-but-hidden target and a nonexistent id reject with the
/// same `InvalidTarget` code. (The VisibilityMap-free seam keeps
/// `TargetMissing` for nonexistent ids — pinned by
/// `attack_rejects_missing_friendly_and_dead_targets`.)
#[test]
fn runtime_fog_hides_missing_and_hidden_targets_behind_one_reject_code() {
    let mut world = World::new();
    let mut map = open_map();
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(25.5, 25.5),
        UnitKind::Worker,
    );
    reveal(&mut world, &map);
    assert!(!visible_to(&world, TeamId(1), GridPos::new(25, 25)));

    let hidden = issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );
    let nonexistent = issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(9))),
    );

    assert_eq!(
        hidden.rejected_units,
        vec![(UnitId(1), RejectReason::InvalidTarget)]
    );
    assert_eq!(
        nonexistent.rejected_units,
        vec![(UnitId(1), RejectReason::InvalidTarget)],
        "GDScript must not distinguish a hidden live target from a nonexistent id"
    );
}

#[test]
fn attack_move_clears_the_dead_target_and_resumes_destination() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Rifleman,
    );
    let defender = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(6.5, 5.5),
        UnitKind::Worker,
    );
    world.get_mut::<Health>(defender).unwrap().current = 8;

    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 5.5)),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(events(&world)[0].killed);

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        world.get::<CombatOrder>(attacker).cloned(),
        Some(CombatOrder::AttackMove {
            destination: GridPos::new(20, 5),
            target: None,
            last_target_cell: None,
        }),
        "the dead target is cleared"
    );
    let order = world
        .get::<MoveOrder>(attacker)
        .expect("resumes destination");
    assert_eq!(order.goal, GridPos::new(20, 5));
}

#[test]
fn attack_move_resumes_destination_when_the_pursued_target_dies_mid_route() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(4.5, 12.5),
        UnitKind::Guard,
    );
    let target = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(7.5, 12.5),
        UnitKind::Worker,
    );
    world.get_mut::<Health>(target).unwrap().current = 5;

    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 12.5)),
    );
    // Acquire the worker; its move then triggers a pursuit replan, so a
    // real pursuit leg (beside the worker, not the destination) is active.
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    world
        .entity_mut(target)
        .insert(SimPosition::new(Vec2::new(7.5, 13.5)));
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        world.get::<MoveOrder>(attacker).unwrap().goal,
        GridPos::new(6, 12),
        "a pursuit leg toward the worker is active"
    );

    // The pursuit leg ended at range (it must not outlive engagement), so
    // the killing blow lands with no stale leg present at all.
    world
        .entity_mut(attacker)
        .insert(SimPosition::new(Vec2::new(6.5, 13.5)));
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(events(&world)[0].killed);
    assert!(
        world.get::<MoveOrder>(attacker).is_none(),
        "the pursuit leg ended when range was reached"
    );

    // The dead target frees the unit immediately — the stale pursuit leg is
    // replaced instead of being waited out.
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    let order = world
        .get::<MoveOrder>(attacker)
        .expect("resumes the destination");
    assert_eq!(order.goal, GridPos::new(20, 12));
}

#[test]
fn attack_move_drops_a_stale_route_once_the_unit_stands_on_the_destination() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(20.5, 5.5),
        UnitKind::Guard,
    );

    // Attack-moving onto the unit's own cell is accepted with no route:
    // the assigned destination is that cell.
    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 5.5)),
    );
    assert_eq!(
        world.get::<CombatOrder>(attacker).cloned(),
        Some(CombatOrder::AttackMove {
            destination: GridPos::new(20, 5),
            target: None,
            last_target_cell: None,
        }),
    );
    assert!(world.get::<MoveOrder>(attacker).is_none());

    // A stale pursuit leg — a dead target's cell — is dropped on the spot
    // instead of marching the unit off its destination.
    world.entity_mut(attacker).insert(MoveOrder {
        waypoints: vec![map.cell_center(GridPos::new(8, 12))],
        next: 0,
        goal: GridPos::new(8, 12),
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        world.get::<MoveOrder>(attacker).is_none(),
        "a leg bound elsewhere ends when the unit already stands on the destination"
    );

    // A leg still bound for the destination is kept while it finishes.
    world.entity_mut(attacker).insert(MoveOrder {
        waypoints: vec![map.cell_center(GridPos::new(20, 5))],
        next: 0,
        goal: GridPos::new(20, 5),
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        world.get::<MoveOrder>(attacker).unwrap().goal,
        GridPos::new(20, 5),
        "a leg bound for the destination is kept"
    );
}

#[test]
fn attack_move_drops_a_stale_route_when_the_destination_replan_fails() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );

    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1)], Vec2::new(20.5, 5.5)),
    );

    // The destination turns unwalkable after acceptance (e.g. a building
    // footprint lands on it) while a stale pursuit leg is still active.
    map.set_blocked(GridPos::new(20, 5), true);
    world.entity_mut(attacker).insert(MoveOrder {
        waypoints: vec![map.cell_center(GridPos::new(8, 12))],
        next: 0,
        goal: GridPos::new(8, 12),
        map_revision: map.revision(),
        last_failed_replan: None,
        confine: None,
    });

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        world.get::<MoveOrder>(attacker).is_none(),
        "a failed re-plan leaves no route — never the stale pursuit leg"
    );
}

#[test]
fn grouped_attack_move_does_not_replan_assigned_destination_legs() {
    let mut world = World::new();
    let mut map = open_map();
    let first = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(4.5, 5.5),
        UnitKind::Guard,
    );
    let second = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(4.5, 6.5),
        UnitKind::Guard,
    );

    issue(
        &mut world,
        &mut map,
        attack_move_command(TeamId(1), &[UnitId(1), UnitId(2)], Vec2::new(20.5, 5.5)),
    );

    // The clicked cell hosts one leg: the second unit is assigned a free
    // neighbor cell, and that assigned goal is what its leg must keep.
    let first_goal = world.get::<MoveOrder>(first).unwrap().goal;
    let second_goal = world.get::<MoveOrder>(second).unwrap().goal;
    assert_eq!(first_goal, GridPos::new(20, 5));
    assert_ne!(
        second_goal, first_goal,
        "the shared click deflects the second unit's leg"
    );

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(world.get::<MoveOrder>(first).is_some());
    assert!(world.get::<MoveOrder>(second).is_some());

    // Both destination legs still active: the next tick must not re-plan.
    let paths = map.path_call_count();
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        map.path_call_count(),
        paths,
        "an assigned destination leg is reused, not replanned"
    );
    assert_eq!(world.get::<MoveOrder>(first).unwrap().goal, first_goal);
    assert_eq!(world.get::<MoveOrder>(second).unwrap().goal, second_goal);
}

#[test]
fn destroy_unit_releases_worker_state_and_index_entry() {
    let mut world = World::new();
    let mut map = open_map();
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    let worker = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(6.5, 5.5),
        UnitKind::Worker,
    );
    let _source = crate::economy::spawn_resource_source(
        &mut world,
        &mut map,
        ResourceId(1),
        ResourceKind::Scrap,
        GridPos::new(9, 5),
        100,
    );
    world.entity_mut(worker).insert((
        WorkerTask::Gathering {
            source: ResourceId(1),
        },
        Carry::Holding {
            kind: crate::catalog::ResourceKind::Scrap,
            amount: std::num::NonZeroU32::new(5).unwrap(),
        },
    ));
    world.get_mut::<Health>(worker).unwrap().current = 10;

    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    assert!(events(&world)[0].killed);
    assert!(
        world.resource::<UnitIndex>().entity(UnitId(2)).is_none(),
        "the dead worker leaves the stable index"
    );
    assert!(
        world.get::<Health>(worker).is_none(),
        "the entity is despawned"
    );
}

#[test]
fn unit_pursuit_refreshes_only_when_the_target_moves_or_the_route_ends() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(4.5, 5.5),
        UnitKind::Guard,
    );
    let target = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(8.5, 5.5),
        UnitKind::Guard,
    );

    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    let initial_paths = map.path_call_count();
    assert!(initial_paths > 0, "the first pursuit paths once");
    let goal = world.get::<MoveOrder>(attacker).unwrap().goal;

    // Same target cell and an active route: pursuit is reused, no new A*.
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(map.path_call_count(), initial_paths);
    assert_eq!(world.get::<MoveOrder>(attacker).unwrap().goal, goal);

    // A target cell change triggers a replan.
    world
        .entity_mut(target)
        .insert(SimPosition::new(Vec2::new(8.5, 9.5)));
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        map.path_call_count() > initial_paths,
        "a moved target replans pursuit"
    );

    // A route that ended is reassigned even against a stationary target.
    let paths_before_end = map.path_call_count();
    world.entity_mut(attacker).remove::<MoveOrder>();
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        map.path_call_count() > paths_before_end,
        "an ended pursuit route is reassigned"
    );
}

#[test]
fn building_pursuit_repaths_only_when_the_route_ends_and_picks_the_nearest_perimeter() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(8.5, 48.5),
        UnitKind::Guard,
    );
    spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(2),
        BuildingKind::ResearchCenter,
        GridPos::new(12, 46),
    );

    issue(
        &mut world,
        &mut map,
        attack_command(
            TeamId(1),
            &[UnitId(1)],
            CombatTarget::Building(BuildingId(1)),
        ),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    let goal = world
        .get::<MoveOrder>(attacker)
        .expect("pursuit route")
        .goal;
    assert_eq!(
        goal,
        GridPos::new(11, 48),
        "the nearest walkable immediate-perimeter cell wins at the combat call site"
    );
    let paths = map.path_call_count();
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        map.path_call_count(),
        paths,
        "a static building never triggers a pursuit replan while the route is active"
    );

    world.entity_mut(attacker).remove::<MoveOrder>();
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(map.path_call_count() > paths, "a ended route is reassigned");
    assert_eq!(world.get::<MoveOrder>(attacker).unwrap().goal, goal);
}

#[test]
fn ranged_pursuit_drops_the_leg_and_stops_closing_at_range() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(4.5, 5.5),
        UnitKind::Rifleman,
    );
    let defender = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(16.5, 5.5),
        UnitKind::Guard,
    );
    let range = unit_spec(UnitKind::Rifleman).combat.unwrap().attack_range;

    issue(
        &mut world,
        &mut map,
        attack_command(TeamId(1), &[UnitId(1)], CombatTarget::Unit(UnitId(2))),
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        world.get::<MoveOrder>(attacker).is_some(),
        "an out-of-range rifleman pursues"
    );

    // March until combat first sees attack range: the pursuit leg must end
    // exactly there so the rifleman stops closing and fights from range.
    let mut settled = None;
    for _ in 0..200 {
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        let position = world.get::<SimPosition>(attacker).unwrap().current;
        if position.distance(world.get::<SimPosition>(defender).unwrap().current) <= range {
            settled = Some(position);
            break;
        }
    }
    let settled = settled.expect("the rifleman must reach attack range");
    // The first combat tick that sees the in-range position ends the leg.
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        world.get::<MoveOrder>(attacker).is_none(),
        "the pursuit leg is dropped the moment range is reached"
    );
    let health_at_range = world.get::<Health>(defender).unwrap().current;
    assert!(
        health_at_range < unit_spec(UnitKind::Guard).max_health,
        "the rifleman already fired on reaching range"
    );

    // Holding position: no closing into melee, and the next shot still
    // lands once the cooldown elapses (8 base; Guard is not the counter target).
    let mut rearmed = false;
    for _ in 0..30 {
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
        step_movement(&mut world, &map, SIM_STEP_SECONDS);
        assert_eq!(
            world.get::<SimPosition>(attacker).unwrap().current,
            settled,
            "the attacker must not close past its first in-range position"
        );
        assert!(world.get::<MoveOrder>(attacker).is_none());
        if !events(&world).is_empty() {
            rearmed = true;
            break;
        }
    }
    assert!(rearmed, "the settled rifleman keeps attacking on cooldown");
    assert_eq!(
        world.get::<Health>(defender).unwrap().current,
        health_at_range - 8
    );
}

/// The building arm of the fog oracle rule: a live-but-hidden enemy
/// building and a nonexistent building id reject with the same
/// `InvalidTarget` code, and revealing the building flips the same command
/// to accepted — so `target_visible` cannot treat a hidden footprint like
/// a missing id.
#[test]
fn runtime_fog_hides_missing_and_hidden_buildings_behind_one_reject_code() {
    let mut world = World::new();
    let mut map = open_map();
    spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(5.5, 5.5),
        UnitKind::Guard,
    );
    spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(2),
        BuildingKind::ResearchCenter,
        GridPos::new(25, 25),
    );
    reveal(&mut world, &map);
    assert!(!visible_to(&world, TeamId(1), GridPos::new(26, 26)));

    let hidden = issue(
        &mut world,
        &mut map,
        attack_command(
            TeamId(1),
            &[UnitId(1)],
            CombatTarget::Building(BuildingId(1)),
        ),
    );
    let nonexistent = issue(
        &mut world,
        &mut map,
        attack_command(
            TeamId(1),
            &[UnitId(1)],
            CombatTarget::Building(BuildingId(9)),
        ),
    );

    assert_eq!(
        hidden.rejected_units,
        vec![(UnitId(1), RejectReason::InvalidTarget)]
    );
    assert_eq!(
        nonexistent.rejected_units,
        vec![(UnitId(1), RejectReason::InvalidTarget)],
        "a hidden live building is indistinguishable from a nonexistent id"
    );

    // March the attacker into vision range of the footprint: the same
    // command now accepts.
    let attacker = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    world
        .entity_mut(attacker)
        .insert(SimPosition::new(Vec2::new(26.5, 23.5)));
    refresh_visibility(&mut world, &map);
    assert!(visible_to(&world, TeamId(1), GridPos::new(26, 26)));
    let accepted = issue(
        &mut world,
        &mut map,
        attack_command(
            TeamId(1),
            &[UnitId(1)],
            CombatTarget::Building(BuildingId(1)),
        ),
    );
    assert_eq!(accepted.accepted_units, vec![UnitId(1)]);
}

#[test]
fn gun_turret_uses_the_nearest_footprint_point_at_its_range_boundary() {
    for (target_x, expected_health) in [(20.0, 30), (20.01, 40)] {
        let mut world = World::new();
        let mut map = open_map();
        let turret = spawn_building(
            &mut world,
            &mut map,
            BuildingId(1),
            TeamId(1),
            BuildingKind::GunTurret,
            GridPos::new(10, 10),
        );
        let target = spawn_combatant(
            &mut world,
            UnitId(2),
            TeamId(2),
            Vec2::new(target_x, 10.5),
            UnitKind::Swarmer,
        );

        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

        assert_eq!(
            world.get::<Health>(target).unwrap().current,
            expected_health
        );
        assert_eq!(world.get::<CombatOrder>(turret), None);
        if target_x == 20.0 {
            assert_eq!(
                world.get::<AttackCooldown>(turret),
                Some(&AttackCooldown(1.0))
            );
            assert_eq!(
                events(&world)[0].attacker,
                CombatTarget::Building(BuildingId(1))
            );
        } else {
            assert!(events(&world).is_empty());
        }
    }
}

#[test]
fn gun_turret_requires_visibility_uses_spitter_counter_and_obeys_cooldown() {
    let mut world = World::new();
    let mut map = open_map();
    let turret = spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(1),
        BuildingKind::GunTurret,
        GridPos::new(10, 10),
    );
    let nearer_non_alien = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(12.5, 10.5),
        UnitKind::Guard,
    );
    let spitter = spawn_combatant(
        &mut world,
        UnitId(3),
        TeamId(2),
        Vec2::new(16.5, 10.5),
        UnitKind::Spitter,
    );
    world.insert_resource(VisibilityMap::default());

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(world.get::<Health>(spitter).unwrap().current, 70);
    assert!(events(&world).is_empty(), "a hidden target is not acquired");

    refresh_visibility(&mut world, &map);
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(world.get::<Health>(spitter).unwrap().current, 55);
    assert_eq!(world.get::<Health>(nearer_non_alien).unwrap().current, 100);
    assert_eq!(
        events(&world)[0].damage,
        15,
        "Spitter counter bonus applies"
    );
    assert_eq!(
        events(&world)[0].target,
        CombatTarget::Unit(UnitId(3)),
        "the turret only acquires enemy alien kinds"
    );
    assert_eq!(
        world.get::<AttackCooldown>(turret),
        Some(&AttackCooldown(1.0))
    );

    step_combat(&mut world, &mut map, 0.5);
    assert_eq!(world.get::<Health>(spitter).unwrap().current, 55);
    assert!(events(&world).is_empty(), "cooldown blocks another shot");
    assert_eq!(world.resource::<CombatEventTotal>().0, 1);
}

#[test]
fn gun_turret_kill_awards_crystals_once_with_building_attacker_identity() {
    let mut world = World::new();
    let mut map = open_map();
    set_team_one_crystals(&mut world, 0);
    spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(1),
        BuildingKind::GunTurret,
        GridPos::new(10, 10),
    );
    let target = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(13.5, 10.5),
        UnitKind::Swarmer,
    );
    world.get_mut::<Health>(target).unwrap().current = 5;

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(world.get::<Unit>(target).is_none());
    assert_eq!(team_one_crystals(&world), 1);
    assert_eq!(
        events(&world)[0].attacker,
        CombatTarget::Building(BuildingId(1))
    );
    assert!(events(&world)[0].killed);

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(team_one_crystals(&world), 1);
    assert_eq!(world.resource::<CombatEventTotal>().0, 1);
}

#[test]
fn sealed_building_pursuit_stamps_blocked_and_stops_researching() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(2),
        Vec2::new(4.5, 12.5),
        UnitKind::Swarmer,
    );
    spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(1),
        BuildingKind::ResearchCenter,
        GridPos::new(24, 10),
    );
    // An impassable column seals every approach cell on the outside.
    for y in 0..map.height() {
        map.set_blocked(GridPos::new(16, y), true);
    }
    world.entity_mut(attacker).insert(CombatOrder::Attack {
        target: CombatTarget::Building(BuildingId(1)),
        last_target_cell: None,
    });

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        world
            .get::<PursuitBlocked>(attacker)
            .is_some_and(|blocked| blocked.revision == map.revision()),
        "a sealed building pursuit records its failure once"
    );
    assert!(world.get::<MoveOrder>(attacker).is_none());

    let calls = map.path_call_count();
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        map.path_call_count(),
        calls,
        "a stamped sealed pursuit runs no search per tick at an unchanged revision"
    );

    // A map change reopens the pursuit: the stamp from the old revision
    // stops matching and the flood runs again — now successfully.
    map.set_blocked(GridPos::new(16, 12), false);
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        world.get::<MoveOrder>(attacker).is_some(),
        "breaching the seal replans the pursuit leg"
    );
    assert!(world.get::<PursuitBlocked>(attacker).is_none());
}

#[test]
fn sealed_unit_pursuit_stamps_and_recovers_when_the_target_moves() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(2),
        Vec2::new(4.5, 12.5),
        UnitKind::Swarmer,
    );
    let worker_cell = GridPos::new(24, 12);
    spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(1),
        map.cell_center(worker_cell),
        UnitKind::Worker,
    );
    // The chased worker stands behind an impassable column.
    for y in 0..map.height() {
        map.set_blocked(GridPos::new(16, y), true);
    }
    world.entity_mut(attacker).insert(CombatOrder::Attack {
        target: CombatTarget::Unit(UnitId(2)),
        last_target_cell: None,
    });

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        world
            .get::<PursuitBlocked>(attacker)
            .is_some_and(|blocked| {
                blocked.revision == map.revision() && blocked.cell == worker_cell
            }),
        "an unreachable chased unit records the pursuit failure"
    );

    let calls = map.path_call_count();
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        map.path_call_count(),
        calls,
        "the stamp suppresses per-tick re-searches at the same cell+revision"
    );

    // The target stepping off the stamped cell reopens the attempt without
    // any map change — still behind the column, so the failure restamps at
    // the new cell rather than searching every tick.
    let sealed_cell = GridPos::new(24, 20);
    let worker = world.resource::<UnitIndex>().entity(UnitId(2)).unwrap();
    world.get_mut::<SimPosition>(worker).unwrap().current = map.cell_center(sealed_cell);
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        world
            .get::<PursuitBlocked>(attacker)
            .is_some_and(|blocked| blocked.cell == sealed_cell),
        "a moved target restamps at its new cell"
    );
    assert!(world.get::<MoveOrder>(attacker).is_none());
}

#[test]
fn crowded_building_pursuit_skips_the_flood_until_a_slot_frees() {
    let mut world = World::new();
    let mut map = open_map();
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(2),
        Vec2::new(4.5, 12.5),
        UnitKind::Swarmer,
    );
    let building = spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(1),
        BuildingKind::ResearchCenter,
        GridPos::new(24, 10),
    );
    // A siege crowd standing on every immediate approach slot leaves the
    // attacker no usable candidate: every slot is reservation-held, so the
    // failure is transient crowding rather than a static seal.
    let footprint = *world.get::<Footprint>(building).unwrap();
    let blockers: Vec<Entity> = approach_slots(&map, footprint, &HashSet::new(), usize::MAX)
        .iter()
        .enumerate()
        .map(|(i, slot)| {
            spawn_combatant(
                &mut world,
                UnitId(10 + i as u32),
                TeamId(2),
                map.cell_center(*slot),
                UnitKind::Swarmer,
            )
        })
        .collect();
    world.entity_mut(attacker).insert(CombatOrder::Attack {
        target: CombatTarget::Building(BuildingId(1)),
        last_target_cell: None,
    });

    let calls = map.path_call_count();
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        map.path_call_count(),
        calls,
        "a fully reserved ring must not pay a reachability search per tick"
    );
    assert!(world.get::<MoveOrder>(attacker).is_none());
    assert!(
        world.get::<PursuitBlocked>(attacker).is_none(),
        "reservation crowding is transient and never stamps"
    );

    // One blocker stepping aside reopens a usable slot: the flood runs and
    // assigns a pursuit leg without any map revision change.
    world
        .entity_mut(blockers[0])
        .insert(SimPosition::new(Vec2::new(4.5, 40.5)));
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        world.get::<MoveOrder>(attacker).is_some(),
        "a freed approach slot replans the pursuit on the next tick"
    );
}

/// The mixed crowded siege the fully-reserved case above misses: every
/// *reachable* approach slot is reservation-held by a standing blocker,
/// so the only unreserved candidates are the sealed east slots. The first
/// fixed tick pays one exhaustive flood and stamps exactly those
/// unreachable candidates; the following fixed ticks at the unchanged
/// revision run no search at all, and a freed reachable slot reopens the
/// flood without a map change.
#[test]
fn crowded_siege_pursuit_with_unreachable_candidates_stamps_and_recovers_on_slot_free() {
    let mut world = World::new();
    let mut map = open_map();
    let _wall = spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(1),
        BuildingKind::Wall,
        GridPos::new(16, 32),
    );
    // Seal the east approach slots (17, 31..=33) in a pocket: a full
    // column at x=18, blocked corridor cells north/south of the pocket
    // at x=17, and blocked west entries at (16, 31) and (16, 33). The
    // pocket cells stay walkable approach slots — unreachable ones.
    for y in 0..map.height() {
        map.set_blocked(GridPos::new(18, y), true);
        if !(31..=33).contains(&y) {
            map.set_blocked(GridPos::new(17, y), true);
        }
    }
    map.set_blocked(GridPos::new(16, 31), true);
    map.set_blocked(GridPos::new(16, 33), true);
    let attacker = spawn_combatant(
        &mut world,
        UnitId(1),
        TeamId(2),
        Vec2::new(4.5, 32.5),
        UnitKind::Swarmer,
    );
    // Blockers stand on every reachable approach slot of the 1×1 wall:
    // the west column. (The north/south cells are blocked terrain, the
    // east slots stay unreserved but unreachable.)
    let reachable_slots = [
        GridPos::new(15, 31),
        GridPos::new(15, 32),
        GridPos::new(15, 33),
    ];
    let blockers: Vec<Entity> = reachable_slots
        .iter()
        .enumerate()
        .map(|(i, slot)| {
            spawn_combatant(
                &mut world,
                UnitId(10 + i as u32),
                TeamId(2),
                map.cell_center(*slot),
                UnitKind::Swarmer,
            )
        })
        .collect();
    // A blocker also holds one unreachable pocket slot: it is excluded from
    // the first candidate set, yet the flood still proves it unreachable, so
    // its later release must reuse the proof instead of re-flooding.
    let pocket_blocker = spawn_combatant(
        &mut world,
        UnitId(13),
        TeamId(2),
        map.cell_center(GridPos::new(17, 32)),
        UnitKind::Swarmer,
    );
    world.entity_mut(attacker).insert(CombatOrder::Attack {
        target: CombatTarget::Building(BuildingId(1)),
        last_target_cell: None,
    });

    let calls_before = map.path_call_count();
    let nodes_before = map.path_node_count();
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        map.path_call_count() - calls_before,
        1,
        "the first crowded pursuit pays exactly one flood"
    );
    assert!(
        map.path_node_count() > nodes_before,
        "the first crowded pursuit flood expanded no nodes"
    );
    assert!(
        world
            .get::<PursuitBlocked>(attacker)
            .is_some_and(|blocked| { blocked.revision == map.revision() && !blocked.sealed }),
        "candidates proven unreachable must stamp the pursuit as reservation-dependent"
    );
    assert!(world.get::<MoveOrder>(attacker).is_none());

    // Fixed-tick play at the unchanged revision and candidate set: the
    // stamp suppresses every repeated search. Runtime is informational.
    let calls_after_first = map.path_call_count();
    let nodes_after_first = map.path_node_count();
    let started = std::time::Instant::now();
    for _ in 0..20 {
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    }
    eprintln!(
        "HPA1352 crowded-siege fixed ticks: 20 ticks in {:?}",
        started.elapsed()
    );
    assert_eq!(
        map.path_call_count(),
        calls_after_first,
        "a stamped crowded pursuit re-searched on a later fixed tick"
    );
    assert_eq!(
        map.path_node_count(),
        nodes_after_first,
        "a stamped crowded pursuit expanded nodes on a later fixed tick"
    );

    // Freeing the reservation-held unreachable slot reuses the flood's
    // proof: the candidate reappears inside the stamped set, so no new
    // search runs and the pursuit stays blocked.
    world
        .entity_mut(pocket_blocker)
        .insert(SimPosition::new(map.cell_center(GridPos::new(4, 60))));
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        map.path_call_count(),
        calls_after_first,
        "freeing a reserved unreachable slot re-opened the flood"
    );
    assert!(world.get::<MoveOrder>(attacker).is_none());
    assert!(
        world.get::<PursuitBlocked>(attacker).is_some(),
        "the reservation-dependent stamp must survive an unreachable slot release"
    );

    // One blocker stepping aside frees a reachable slot outside the
    // stamped set: the flood runs again and assigns the pursuit leg
    // without any map revision change.
    world
        .entity_mut(blockers[1])
        .insert(SimPosition::new(map.cell_center(GridPos::new(4, 60))));
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert!(
        map.path_call_count() > calls_after_first,
        "a freed reachable slot must re-flood and replan the crowded pursuit"
    );
    assert!(
        world.get::<MoveOrder>(attacker).is_some(),
        "a freed reachable slot replans the crowded pursuit"
    );
    assert!(world.get::<PursuitBlocked>(attacker).is_none());
}

/// Cooldown ticking splits by attacker class: in the same cold world and
/// the same tick, a unit attacker drains at real time while a completed Gun
/// Turret drains at surface efficiency.
#[test]
fn cold_world_ticks_turret_cooldowns_scaled_and_unit_cooldowns_realtime() {
    let mut world = World::new();
    let mut map = open_map();
    let turret = spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(1),
        BuildingKind::GunTurret,
        GridPos::new(10, 10),
    );
    let unit = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(1),
        Vec2::new(20.5, 20.5),
        UnitKind::Guard,
    );
    world.get_mut::<AttackCooldown>(turret).unwrap().0 = 1.0;
    world.get_mut::<AttackCooldown>(unit).unwrap().0 = 1.0;
    world.insert_resource(HeatState {
        supply: 0,
        demand: 4,
        ..HeatState::default()
    });

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    let expected_unit = (1.0 - SIM_STEP_SECONDS).max(0.0);
    let expected_turret = (1.0 - SIM_STEP_SECONDS * MIN_SURFACE_EFFICIENCY).max(0.0);
    assert_eq!(
        world.get::<AttackCooldown>(unit),
        Some(&AttackCooldown(expected_unit)),
        "unit attackers keep real-time cooldowns under cold"
    );
    assert_eq!(
        world.get::<AttackCooldown>(turret),
        Some(&AttackCooldown(expected_turret)),
        "completed turret attackers drain at surface efficiency"
    );
}

/// A cold turret's strike still installs the NOMINAL catalogue cooldown —
/// only the drain is scaled, never the installed value.
#[test]
fn cold_turret_strike_installs_the_nominal_cooldown() {
    let mut world = World::new();
    let mut map = open_map();
    let turret = spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(1),
        BuildingKind::GunTurret,
        GridPos::new(10, 10),
    );
    let swarmer = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(12.5, 10.5),
        UnitKind::Swarmer,
    );
    world.insert_resource(HeatState {
        supply: 0,
        demand: 4,
        ..HeatState::default()
    });

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    assert_eq!(
        world.get::<Health>(swarmer).unwrap().current,
        30,
        "the strike lands at full nominal damage"
    );
    assert_eq!(
        world.get::<AttackCooldown>(turret),
        Some(&AttackCooldown(1.0)),
        "the strike installs the nominal cooldown regardless of cold"
    );
}

/// Cold recovery cadence: a nominal 1.0 s cooldown drains 79 cold ticks down
/// to a sliver (0.25× rate), and the moment the world warms the remaining
/// fraction clears at the full rate on the very next tick.
#[test]
fn cold_turret_cooldown_recovers_at_full_rate_once_warm() {
    let mut world = World::new();
    let mut map = open_map();
    let turret = spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(1),
        BuildingKind::GunTurret,
        GridPos::new(10, 10),
    );
    world.get_mut::<AttackCooldown>(turret).unwrap().0 = 1.0;
    world.insert_resource(HeatState {
        supply: 0,
        demand: 4,
        ..HeatState::default()
    });

    for _ in 0..79 {
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    }
    let cold_remaining = world.get::<AttackCooldown>(turret).unwrap().0;
    let expected = 1.0 - 79.0 * SIM_STEP_SECONDS * MIN_SURFACE_EFFICIENCY;
    assert!(
        cold_remaining > 0.0,
        "cold must not clear one nominal second within 79 ticks"
    );
    assert!(
        (cold_remaining - expected).abs() < 1e-4,
        "cold drain {cold_remaining} deviates from the 0.25× rate {expected}"
    );

    world.insert_resource(HeatState {
        supply: 1,
        demand: 0,
        ..HeatState::default()
    });
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        world.get::<AttackCooldown>(turret),
        Some(&AttackCooldown(0.0)),
        "warming clears the remaining fraction at the full rate"
    );
}

/// The Flame Tower's short range is measured from the nearest footprint
/// point like every tower: exactly 3 cells away hits, a hair beyond does
/// not. Its Swarmer counter adds +10 to the 20 base damage; a non-counter
/// alien in the same range takes the base.
#[test]
fn flame_tower_obeys_short_range_and_swarmer_counter() {
    for (target_x, expected_health) in [(15.0, 10), (15.01, 40)] {
        let mut world = World::new();
        let mut map = open_map();
        spawn_building(
            &mut world,
            &mut map,
            BuildingId(1),
            TeamId(1),
            BuildingKind::FlameTower,
            GridPos::new(10, 10),
        );
        let swarmer = spawn_combatant(
            &mut world,
            UnitId(2),
            TeamId(2),
            Vec2::new(target_x, 10.5),
            UnitKind::Swarmer,
        );

        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

        assert_eq!(
            world.get::<Health>(swarmer).unwrap().current,
            expected_health,
            "x={target_x}: 20 base + 10 Swarmer counter inside range 3"
        );
        if target_x == 15.0 {
            let tower = world
                .resource::<BuildingIndex>()
                .entity(BuildingId(1))
                .unwrap();
            assert_eq!(
                world.get::<AttackCooldown>(tower),
                Some(&AttackCooldown(1.0)),
                "the strike installs the catalogue 1.0 s cooldown"
            );
        } else {
            assert!(events(&world).is_empty());
        }
    }

    // A Brute — not the counter target — in range takes only base damage.
    let mut world = World::new();
    let mut map = open_map();
    spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(1),
        BuildingKind::FlameTower,
        GridPos::new(10, 10),
    );
    let brute = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(13.5, 10.5),
        UnitKind::Brute,
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        world.get::<Health>(brute).unwrap().current,
        280,
        "no counter bonus vs Brute"
    );
    assert_eq!(events(&world)[0].damage, 20);
}

/// The Crystal Lance's 10-cell reach outranges the Gun Turret: a Brute at
/// the boundary takes counter-boosted damage while a Swarmer inside the
/// same range takes only the 30 base. Its slower cadence installs the
/// catalogue 1.5 s cooldown on strike.
#[test]
fn crystal_lance_obeys_long_range_and_brute_counter() {
    for (target_x, expected_health) in [(22.0, 255), (22.01, 300)] {
        let mut world = World::new();
        let mut map = open_map();
        spawn_building(
            &mut world,
            &mut map,
            BuildingId(1),
            TeamId(1),
            BuildingKind::CrystalLance,
            GridPos::new(10, 10),
        );
        let brute = spawn_combatant(
            &mut world,
            UnitId(2),
            TeamId(2),
            Vec2::new(target_x, 10.5),
            UnitKind::Brute,
        );

        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

        assert_eq!(
            world.get::<Health>(brute).unwrap().current,
            expected_health,
            "x={target_x}: 30 base + 15 Brute counter inside range 10"
        );
        if target_x == 22.0 {
            let tower = world
                .resource::<BuildingIndex>()
                .entity(BuildingId(1))
                .unwrap();
            assert_eq!(
                world.get::<AttackCooldown>(tower),
                Some(&AttackCooldown(1.5)),
                "the strike installs the catalogue 1.5 s cooldown"
            );
            assert_eq!(events(&world)[0].damage, 45);
        } else {
            assert!(events(&world).is_empty());
        }
    }

    // A Swarmer — not the counter target — in range takes only base damage.
    let mut world = World::new();
    let mut map = open_map();
    spawn_building(
        &mut world,
        &mut map,
        BuildingId(1),
        TeamId(1),
        BuildingKind::CrystalLance,
        GridPos::new(10, 10),
    );
    let swarmer = spawn_combatant(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(20.5, 10.5),
        UnitKind::Swarmer,
    );
    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(
        world.get::<Health>(swarmer).unwrap().current,
        10,
        "no counter bonus vs Swarmer"
    );
    assert_eq!(events(&world)[0].damage, 30);
}

/// Tower kills credit the shared alien Crystal reward through the same
/// strike path as the Gun Turret: the Flame Tower's Swarmer pays 1 and
/// the Crystal Lance's Brute pays 5, each recorded once with the
/// building's attacker identity.
#[test]
fn advanced_tower_kills_award_the_victims_crystal_reward() {
    for (kind, victim, victim_health, reward) in [
        (BuildingKind::FlameTower, UnitKind::Swarmer, 30, 1),
        (BuildingKind::CrystalLance, UnitKind::Brute, 45, 5),
    ] {
        let mut world = World::new();
        let mut map = open_map();
        set_team_one_crystals(&mut world, 0);
        spawn_building(
            &mut world,
            &mut map,
            BuildingId(1),
            TeamId(1),
            kind,
            GridPos::new(10, 10),
        );
        let target = spawn_combatant(
            &mut world,
            UnitId(2),
            TeamId(2),
            Vec2::new(13.5, 10.5),
            victim,
        );
        world.get_mut::<Health>(target).unwrap().current = victim_health;

        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

        assert!(
            world.get::<Unit>(target).is_none(),
            "{kind:?} must kill {victim:?}"
        );
        assert_eq!(team_one_crystals(&world), reward, "{kind:?} kill credit");
        assert!(events(&world)[0].killed);
        assert_eq!(
            events(&world)[0].attacker,
            CombatTarget::Building(BuildingId(1))
        );

        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
        assert_eq!(
            team_one_crystals(&world),
            reward,
            "{kind:?} must award exactly once"
        );
    }
}

/// The advanced towers' cooldown drain follows the fuel-driven surface
/// efficiency like every completed building attacker: an unfueled furnace
/// drops efficiency to the floor (0.25×) while a Coal-stocked furnace
/// restores the full rate — the same heat chain, no second tower path.
#[test]
fn fuel_dependent_cold_scales_advanced_tower_cooldown_drain() {
    for kind in [BuildingKind::FlameTower, BuildingKind::CrystalLance] {
        let mut world = World::new();
        let mut map = open_map();
        let tower = spawn_building(
            &mut world,
            &mut map,
            BuildingId(1),
            TeamId(1),
            kind,
            GridPos::new(10, 10),
        );
        spawn_building(
            &mut world,
            &mut map,
            BuildingId(2),
            TeamId(1),
            BuildingKind::CoalFurnace,
            GridPos::new(20, 10),
        );
        world.get_mut::<AttackCooldown>(tower).unwrap().0 = 1.0;

        // Unfueled: no Team 1 Coal → the furnace supplies nothing and the
        // tower's own demand alone floors surface efficiency at 0.25.
        step_heat(&mut world, SIM_STEP_SECONDS);
        assert_eq!(surface_efficiency(&world), MIN_SURFACE_EFFICIENCY);
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
        let expected_cold = (1.0 - SIM_STEP_SECONDS * MIN_SURFACE_EFFICIENCY).max(0.0);
        assert_eq!(
            world.get::<AttackCooldown>(tower),
            Some(&AttackCooldown(expected_cold)),
            "{kind:?} must drain at the unfueled floor"
        );

        // Fueled: stocked Coal lights the furnace, supply outstrips the
        // tower demand and the next tick drains at the full rate.
        let mut economy = TeamEconomy::default();
        economy.insert_team(
            TeamId(1),
            ResourceStockpile {
                coal: 10,
                ..ResourceStockpile::default()
            },
        );
        world.insert_resource(economy);
        step_heat(&mut world, SIM_STEP_SECONDS);
        assert_eq!(surface_efficiency(&world), 1.0);
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
        let expected_warm = (expected_cold - SIM_STEP_SECONDS).max(0.0);
        assert_eq!(
            world.get::<AttackCooldown>(tower),
            Some(&AttackCooldown(expected_warm)),
            "{kind:?} must drain at the fueled full rate"
        );
    }
}

#[test]
fn lost_gates_ignore_non_team_one_completed_gates() {
    let mut world = World::new();
    let mut map = GridMap::new(32, 64);
    let cell = GridPos::new(5, 5);
    let spec = building_spec(BuildingKind::Gate);
    let footprint = Footprint::new(cell, spec.width, spec.height);
    for footprint_cell in footprint.cells() {
        map.set_blocked(footprint_cell, true);
    }
    let id = BuildingId(1);
    let entity = world
        .spawn((
            Building {
                id,
                team: TeamId(2),
                kind: BuildingKind::Gate,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete: true,
                },
            },
            footprint,
            Health {
                current: spec.max_health,
                max: spec.max_health,
            },
        ))
        .id();
    world.insert_resource(BuildingIndex::default());
    world.resource_mut::<BuildingIndex>().insert(id, entity);

    destroy_building(&mut world, &mut map, entity);

    assert!(
        world.get_resource::<LostGates>().is_none(),
        "a non-Team-1 Gate must not enter Team 1's lost-Gate list"
    );
}

#[test]
fn lost_gates_record_completed_gate_deaths_and_clear_on_placement_and_reset() {
    let mut world = World::new();
    let mut map = GridMap::new(32, 64);
    let mut economy = TeamEconomy::default();
    economy.insert_team(
        TeamId(1),
        ResourceStockpile {
            food: 1000,
            scrap: 1000,
            coal: 1000,
            crystals: 0,
        },
    );
    world.insert_resource(economy);
    world.insert_resource(IdAllocator::new(1, 1, 1));

    let gate_cell = GridPos::new(5, 5);
    let gate = spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::Gate,
        gate_cell,
    );
    let gate_entity = world.resource::<BuildingIndex>().entity(gate).unwrap();
    destroy_building(&mut world, &mut map, gate_entity);
    assert_eq!(
        world.resource::<LostGates>().0,
        vec![gate_cell],
        "a completed Gate's death records its cell"
    );
    assert!(map.is_walkable(gate_cell));

    let placed = issue(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Wall,
            anchor: gate_cell,
        },
    );
    assert_eq!(
        placed.reject, None,
        "placement on the destroyed Gate's cell rejected: {placed:?}"
    );
    assert!(
        world.resource::<LostGates>().0.is_empty(),
        "placing on the cell clears the lost Gate"
    );

    // A destroyed Gate site (incomplete) leaves no broken gatehouse mark.
    let site_cell = GridPos::new(8, 5);
    let site_placed = issue(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind: BuildingKind::Gate,
            anchor: site_cell,
        },
    );
    assert_eq!(
        site_placed.reject, None,
        "Gate site placement rejected: {site_placed:?}"
    );
    let site_entity = world
        .resource::<BuildingIndex>()
        .iter()
        .find_map(|(_, entity)| {
            world
                .get::<Footprint>(*entity)
                .is_some_and(|footprint| footprint.anchor == site_cell)
                .then_some(*entity)
        })
        .expect("placed Gate site indexed");
    assert!(
        !world
            .get::<Building>(site_entity)
            .unwrap()
            .construction
            .complete
    );
    destroy_building(&mut world, &mut map, site_entity);
    assert!(
        world.resource::<LostGates>().0.is_empty(),
        "a destroyed Gate site leaves no mark"
    );

    let second_cell = GridPos::new(11, 5);
    let second = spawn_completed_building(
        &mut world,
        &mut map,
        TeamId(1),
        BuildingKind::Gate,
        second_cell,
    );
    let second_entity = world.resource::<BuildingIndex>().entity(second).unwrap();
    destroy_building(&mut world, &mut map, second_entity);
    assert_eq!(world.resource::<LostGates>().0, vec![second_cell]);
    clear_match_world(&mut world);
    assert!(
        world.get_resource::<LostGates>().is_none(),
        "reset clears the lost Gate list"
    );
}
