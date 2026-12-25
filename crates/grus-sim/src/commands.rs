use std::collections::{HashMap, HashSet};

use bevy::math::Vec2;
use bevy::prelude::{Entity, Resource, World};

use crate::buildings::{apply_place_building, apply_resume_construction};
use crate::catalog::{BuildingKind, RoomKind, UnitKind, unit_spec};
use crate::combat::{
    AttackCooldown, CombatOrder, CombatTarget, Health, LostGates, resolve_target, target_eligible,
};
use crate::economy::{apply_gather, cancel_unit_activity};
use crate::fixture::{starting_city_area, starting_wall_interior};
use crate::ids::{BuildingId, ResourceId, TeamId, UnitId};
use crate::map::{Footprint, GridMap, GridPos, ReachabilityCache};
use crate::movement::{MoveOrder, SimPosition, Unit};
use crate::production::{apply_enqueue_unit, apply_set_rally};
use crate::research::apply_analyze;
use crate::session::gameplay_active;
use crate::underground::{apply_build_room, apply_excavate};
use crate::visibility::{VisibilityMap, move_goal_counts_as_occupancy, unit_counts_as_occupancy};

#[derive(Clone, Debug, PartialEq)]
pub enum UnitCommandKind {
    Move { target: Vec2 },
    AttackMove { target: Vec2 },
    Stop,
}

#[derive(Clone, Debug, PartialEq)]
pub struct UnitCommand {
    pub issuer: TeamId,
    pub units: Vec<UnitId>,
    pub kind: UnitCommandKind,
}

/// Top-level player command. Grows only when its owning behavior lands.
#[derive(Clone, Debug, PartialEq)]
pub enum PlayerCommand {
    Units(UnitCommand),
    PlaceBuilding {
        issuer: TeamId,
        kind: BuildingKind,
        anchor: GridPos,
    },
    ResumeConstruction {
        issuer: TeamId,
        workers: Vec<UnitId>,
        building: BuildingId,
    },
    Gather {
        issuer: TeamId,
        workers: Vec<UnitId>,
        source: ResourceId,
    },
    EnqueueUnit {
        issuer: TeamId,
        building: BuildingId,
        kind: UnitKind,
    },
    SetRally {
        issuer: TeamId,
        building: BuildingId,
        target: GridPos,
    },
    Attack {
        issuer: TeamId,
        units: Vec<UnitId>,
        target: CombatTarget,
    },
    /// One immediate Crystals-to-research conversion at the issuer's
    /// completed Research Center — never a production-queue job.
    Analyze {
        issuer: TeamId,
        building: BuildingId,
    },
    /// Start the single paid dig one level below the completed depth —
    /// the global underground panel action, no building selection: the
    /// Research Center is the uniquely seeded core and its liveness is
    /// checked inside the command.
    Excavate {
        issuer: TeamId,
    },
    /// Place one room of `kind` in a completed level's `slot` — the
    /// global underground panel action, no building selection needed.
    BuildRoom {
        issuer: TeamId,
        level: u32,
        slot: u8,
        kind: RoomKind,
    },
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RejectReason {
    UnknownUnit,
    NotOwned,
    NotWorker,
    Unreachable,
    Crowded,
    SourceMissing,
    BuildingMissing,
    Locked,
    InsufficientResources,
    OutOfBounds,
    Occupied,
    WrongProducer,
    PopulationFull,
    NoSpawnSpace,
    NotCombatant,
    TargetMissing,
    InvalidTarget,
    SessionLocked,
    /// Appended last: numeric reject codes are a wire contract asserted by
    /// GDScript smokes, so prior variants must never be reordered.
    Unexplored,
    /// Another dig is already running — only one excavation may be active.
    ExcavationInProgress,
}

/// Typed result of one player command. Batch unit commands report per-unit
/// outcomes; single building/production commands use `reject`.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct CommandResult {
    pub accepted_units: Vec<UnitId>,
    pub rejected_units: Vec<(UnitId, RejectReason)>,
    pub reject: Option<RejectReason>,
}

#[derive(Debug, Default, Resource)]
pub struct UnitIndex(HashMap<UnitId, Entity>);

impl UnitIndex {
    pub fn entity(&self, id: UnitId) -> Option<Entity> {
        self.0.get(&id).copied()
    }

    pub fn iter(&self) -> impl Iterator<Item = (&UnitId, &Entity)> {
        self.0.iter()
    }

    pub(crate) fn remove(&mut self, id: UnitId) {
        self.0.remove(&id);
    }
}

/// Live unit ids of `team` matching `pred`, in stable-id order — the
/// single census ordering shared by the wave director, fixtures, bridge
/// snapshots, and tests.
pub fn sorted_unit_ids(world: &World, team: TeamId, pred: impl Fn(&Unit) -> bool) -> Vec<UnitId> {
    let mut ids: Vec<UnitId> = world
        .get_resource::<UnitIndex>()
        .map(|index| {
            index
                .iter()
                .filter_map(|(id, entity)| {
                    world
                        .get::<Unit>(*entity)
                        .filter(|unit| unit.team == team && pred(unit))
                        .map(|_| *id)
                })
                .collect()
        })
        .unwrap_or_default();
    ids.sort_unstable();
    ids
}

/// Spawns one unit registered in `UnitIndex`, carrying its catalogue
/// `Health` at full value and a ready `AttackCooldown`.
pub fn spawn_unit(
    world: &mut World,
    id: UnitId,
    team: TeamId,
    position: Vec2,
    kind: UnitKind,
    speed: f32,
) -> Entity {
    let spec = unit_spec(kind);
    let entity = world
        .spawn((
            Unit {
                id,
                team,
                kind,
                speed,
            },
            SimPosition::new(position),
            Health {
                current: spec.max_health,
                max: spec.max_health,
            },
            AttackCooldown::default(),
        ))
        .id();
    let mut index = world.get_resource_or_insert_with(UnitIndex::default);
    assert!(
        index.0.insert(id, entity).is_none(),
        "duplicate UnitId {id:?}"
    );
    entity
}

pub fn apply_player_command(
    world: &mut World,
    map: &mut GridMap,
    command: PlayerCommand,
) -> CommandResult {
    apply_player_command_inner(world, map, command, None)
}

/// Command application with a caller-owned reachability memo. Wave launch and
/// retry dispatch one command per alien, so their shared memo keeps exhausted
/// components alive across the whole pass; ordinary player commands
/// use the per-command memo inside `apply_unit_command`.
pub(crate) fn apply_player_command_memoized(
    world: &mut World,
    map: &mut GridMap,
    command: PlayerCommand,
    reachability: &mut ReachabilityCache,
) -> CommandResult {
    apply_player_command_inner(world, map, command, Some(reachability))
}

fn apply_player_command_inner(
    world: &mut World,
    map: &mut GridMap,
    command: PlayerCommand,
    reachability: Option<&mut ReachabilityCache>,
) -> CommandResult {
    // One gate for every gameplay command kind: an explicit session outside
    // Playing locks orders; an absent session (pure sim, benchmark) stays open.
    if !gameplay_active(world) {
        return CommandResult {
            reject: Some(RejectReason::SessionLocked),
            ..CommandResult::default()
        };
    }
    match command {
        PlayerCommand::Units(units) => apply_unit_command(world, map, units, reachability),
        PlayerCommand::PlaceBuilding {
            issuer,
            kind,
            anchor,
        } => apply_place_building(world, map, issuer, kind, anchor),
        PlayerCommand::ResumeConstruction {
            issuer,
            workers,
            building,
        } => apply_resume_construction(world, map, issuer, workers, building),
        PlayerCommand::Gather {
            issuer,
            workers,
            source,
        } => apply_gather(world, map, issuer, workers, source),
        PlayerCommand::EnqueueUnit {
            issuer,
            building,
            kind,
        } => apply_enqueue_unit(world, issuer, building, kind),
        PlayerCommand::SetRally {
            issuer,
            building,
            target,
        } => apply_set_rally(world, issuer, building, target),
        PlayerCommand::Attack {
            issuer,
            units,
            target,
        } => apply_attack(world, issuer, units, target),
        PlayerCommand::Analyze { issuer, building } => apply_analyze(world, issuer, building),
        PlayerCommand::Excavate { issuer } => apply_excavate(world, issuer),
        PlayerCommand::BuildRoom {
            issuer,
            level,
            slot,
            kind,
        } => apply_build_room(world, issuer, level, slot, kind),
    }
}

/// Direct Attack: validates per unit (owned → combatant → target exists →
/// target eligible through the one `target_eligible` seam) before touching
/// any state; an accepted unit then cancels its prior activity through the
/// shared helper and receives a fresh `CombatOrder::Attack`.
///
/// Under runtime visibility the attack command must not become an
/// id-enumeration oracle: a nonexistent target and a live-but-hidden target
/// both reject `InvalidTarget`. `TargetMissing` survives only in the
/// full-information (VisibilityMap-free) pure-sim seam.
fn apply_attack(
    world: &mut World,
    issuer: TeamId,
    mut units: Vec<UnitId>,
    target: CombatTarget,
) -> CommandResult {
    units.sort_unstable();
    units.dedup();
    let mut outcome = CommandResult::default();
    let runtime_visibility = world.get_resource::<VisibilityMap>().is_some();

    for id in units {
        let entity = match owned_unit_entity(world, id, issuer) {
            Ok(entity) => entity,
            Err(reason) => {
                outcome.rejected_units.push((id, reason));
                continue;
            }
        };
        if world
            .get::<Unit>(entity)
            .is_none_or(|unit| unit_spec(unit.kind).combat.is_none())
        {
            outcome
                .rejected_units
                .push((id, RejectReason::NotCombatant));
            continue;
        }
        if resolve_target(world, target).is_none() {
            let reason = if runtime_visibility {
                RejectReason::InvalidTarget
            } else {
                RejectReason::TargetMissing
            };
            outcome.rejected_units.push((id, reason));
            continue;
        }
        if !target_eligible(world, issuer, target) {
            outcome
                .rejected_units
                .push((id, RejectReason::InvalidTarget));
            continue;
        }
        // Fully validated: cancel the unit's previous activity before
        // installing the combat order.
        cancel_unit_activity(world, entity);
        world.entity_mut(entity).insert(CombatOrder::Attack {
            target,
            last_target_cell: None,
        });
        outcome.accepted_units.push(id);
    }

    outcome
}

fn apply_unit_command(
    world: &mut World,
    map: &mut GridMap,
    command: UnitCommand,
    batch_reachability: Option<&mut ReachabilityCache>,
) -> CommandResult {
    let UnitCommand {
        issuer,
        mut units,
        kind,
    } = command;
    units.sort_unstable();
    units.dedup();

    let mut outcome = CommandResult::default();

    match kind {
        UnitCommandKind::AttackMove { target } => {
            // Per-unit: owned → combatant → reachable destination. Player
            // soldiers accept standing Gates as a search center and keep
            // resting cells >= 2 cells apart (Chebyshev) on the ordered side
            // of the city wall; aliens and non-player-soldiers stay on the
            // existing `plan_move_route` fast path. Reachability is probed
            // once at accept time through the shared memo; an unreachable
            // destination leaves prior state untouched.
            let destination = map.world_to_cell(target);
            let mut local_reachability = ReachabilityCache::default();
            let reachability = match batch_reachability {
                Some(cache) => cache,
                None => &mut local_reachability,
            };
            let mut state = if issuer == TeamId(1) {
                plan_soldier_command(world, map, issuer, &units, destination, reachability)
            } else {
                SoldierCommandState::default()
            };
            for id in units {
                let entity = match owned_unit_entity(world, id, issuer) {
                    Ok(entity) => entity,
                    Err(reason) => {
                        outcome.rejected_units.push((id, reason));
                        continue;
                    }
                };
                let Some(unit) = world.get::<Unit>(entity).copied() else {
                    outcome.rejected_units.push((id, RejectReason::UnknownUnit));
                    continue;
                };
                if unit_spec(unit.kind).combat.is_none() {
                    outcome
                        .rejected_units
                        .push((id, RejectReason::NotCombatant));
                    continue;
                }
                if is_player_soldier(&unit) {
                    match assign_player_soldier_slot(
                        world,
                        map,
                        issuer,
                        entity,
                        id,
                        destination,
                        &mut state,
                        reachability,
                    ) {
                        Ok(goal) => {
                            world.entity_mut(entity).insert(CombatOrder::AttackMove {
                                destination: goal,
                                target: None,
                                last_target_cell: None,
                            });
                            outcome.accepted_units.push(id);
                        }
                        Err(reason) => outcome.rejected_units.push((id, reason)),
                    }
                    continue;
                }
                if !map.is_walkable(destination) {
                    outcome.rejected_units.push((id, RejectReason::Unreachable));
                    continue;
                }
                let Some(position) = world.get::<SimPosition>(entity).copied() else {
                    outcome.rejected_units.push((id, RejectReason::UnknownUnit));
                    continue;
                };
                let start = map.world_to_cell(position.current);
                let Some((goal, waypoints)) =
                    plan_move_route(world, map, entity, start, destination, reachability)
                else {
                    outcome.rejected_units.push((id, RejectReason::Unreachable));
                    continue;
                };
                // Reachable: cancel prior activity, then install the probed
                // route and order. The order anchors the planner's accepted
                // goal — a neighbor cell when the click was already claimed —
                // so `resume_destination` recognizes this leg as its own
                // instead of re-planning toward the clicked cell every tick.
                cancel_unit_activity(world, entity);
                if !waypoints.is_empty() {
                    world.entity_mut(entity).insert(MoveOrder {
                        waypoints,
                        next: 0,
                        goal,
                        map_revision: map.revision(),
                        last_failed_replan: None,
                        confine: None,
                    });
                }
                world.entity_mut(entity).insert(CombatOrder::AttackMove {
                    destination: goal,
                    target: None,
                    last_target_cell: None,
                });
                outcome.accepted_units.push(id);
            }
        }
        UnitCommandKind::Stop => {
            for id in units {
                match owned_unit_entity(world, id, issuer) {
                    Ok(entity) => {
                        // Stop is unconditional activity cancellation.
                        cancel_unit_activity(world, entity);
                        outcome.accepted_units.push(id);
                    }
                    Err(reason) => outcome.rejected_units.push((id, reason)),
                }
            }
        }
        UnitCommandKind::Move { target } => {
            let target_cell = map.world_to_cell(target);
            let target_is_walkable = map.is_walkable(target_cell);
            let count = units.len();
            let mut local_reachability = ReachabilityCache::default();
            let reachability = match batch_reachability {
                Some(cache) => cache,
                None => &mut local_reachability,
            };

            let mut state =
                plan_soldier_command(world, map, issuer, &units, target_cell, reachability);
            let mut ordinary_slots = None;

            for id in units {
                let entity = match owned_unit_entity(world, id, issuer) {
                    Ok(entity) => entity,
                    Err(reason) => {
                        // Rejected before any reservation is touched: the unit
                        // keeps its current cell and existing goal reserved.
                        outcome.rejected_units.push((id, reason));
                        continue;
                    }
                };
                let soldier = world.get::<Unit>(entity).is_some_and(is_player_soldier);

                if soldier {
                    match assign_player_soldier_slot(
                        world,
                        map,
                        issuer,
                        entity,
                        id,
                        target_cell,
                        &mut state,
                        reachability,
                    ) {
                        Ok(_) => outcome.accepted_units.push(id),
                        Err(reason) => outcome.rejected_units.push((id, reason)),
                    }
                    continue;
                }
                if !target_is_walkable {
                    outcome.rejected_units.push((id, RejectReason::Unreachable));
                    continue;
                }

                let Some(position) = world.get::<SimPosition>(entity).copied() else {
                    outcome.rejected_units.push((id, RejectReason::UnknownUnit));
                    continue;
                };
                let start = map.world_to_cell(position.current);
                let old_goal = world.get::<MoveOrder>(entity).map(|order| order.goal);
                // Tentatively release this unit's old reservations; if no
                // replacement slot is accepted below, restore them so a rejected
                // unit keeps its place reserved against the rest of the command.
                release_slot(&mut state.used_slots, start);
                if let Some(goal) = old_goal {
                    release_slot(&mut state.used_slots, goal);
                }
                let slots = ordinary_slots.get_or_insert_with(|| {
                    destination_slots(map, target_cell, count, &state.non_commanded_used)
                });
                let candidates: Vec<GridPos> = slots
                    .iter()
                    .copied()
                    .filter(|slot| !slot_taken(&state.used_slots, slot))
                    .collect();
                let Some((slot, waypoints)) =
                    pick_first_reachable_memoized(map, issuer, start, &candidates, reachability)
                else {
                    reserve_slot(&mut state.used_slots, start);
                    if let Some(goal) = old_goal {
                        reserve_slot(&mut state.used_slots, goal);
                    }
                    outcome.rejected_units.push((id, RejectReason::Unreachable));
                    continue;
                };

                reserve_slot(&mut state.used_slots, slot);
                // Accepted replacement: cancel the unit's previous activity
                // (which also drops its old order) before installing the new
                // route. Rejected units above never reach this.
                cancel_unit_activity(world, entity);
                if !waypoints.is_empty() {
                    world.entity_mut(entity).insert(MoveOrder {
                        waypoints,
                        next: 0,
                        goal: slot,
                        map_revision: map.revision(),
                        last_failed_replan: None,
                        confine: None,
                    });
                }
                outcome.accepted_units.push(id);
            }
        }
    }

    outcome
}

pub(crate) fn owned_unit_entity(
    world: &World,
    id: UnitId,
    issuer: TeamId,
) -> Result<Entity, RejectReason> {
    let entity = world
        .get_resource::<UnitIndex>()
        .and_then(|index| index.entity(id))
        .ok_or(RejectReason::UnknownUnit)?;
    let unit = world.get::<Unit>(entity).ok_or(RejectReason::UnknownUnit)?;

    if unit.team != issuer {
        return Err(RejectReason::NotOwned);
    }

    Ok(entity)
}

/// Assigns one unit a normal Move toward `target` using the Move command's
/// destination generation and reservation seeding, so the assignment cannot
/// claim a cell another live unit stands on or already has a `MoveOrder`
/// goal for. Returns the assigned goal cell, or `None` when no reachable
/// free slot exists (the caller leaves the unit where it is). Used by combat
/// pursuit and return; player rally routes through `assign_rally_move_toward`.
pub(crate) fn assign_move_toward(
    world: &mut World,
    map: &GridMap,
    entity: Entity,
    start: GridPos,
    target: GridPos,
) -> Option<GridPos> {
    let mut reachability = ReachabilityCache::default();
    let (goal, waypoints) = plan_move_route(world, map, entity, start, target, &mut reachability)?;
    if !waypoints.is_empty() {
        world.entity_mut(entity).insert(MoveOrder {
            waypoints,
            next: 0,
            goal,
            map_revision: map.revision(),
            last_failed_replan: None,
            confine: None,
        });
    }
    Some(goal)
}

/// Assigns one newly trained unit its rally Move toward `target`. Player
/// soldiers (`TeamId(1)`, `Guard`/`Rifleman`) accept standing Gates as a
/// search center and stay >= 2 cells (Chebyshev) from other resting friendly
/// soldiers on the ordered side of the city wall; workers keep
/// `assign_move_toward`.
pub(crate) fn assign_rally_move_toward(
    world: &mut World,
    map: &GridMap,
    entity: Entity,
    start: GridPos,
    target: GridPos,
) -> Option<GridPos> {
    let unit = world.get::<Unit>(entity).copied()?;
    if !is_player_soldier(&unit) {
        return assign_move_toward(world, map, entity, start, target);
    }
    if !soldier_target_allowed(map, target) {
        return None;
    }
    let excluding = HashSet::from([unit.id]);
    let (mut used_slots, non_commanded_used) =
        seed_unit_command_reservations(world, map, unit.team, &excluding);
    release_slot(&mut used_slots, start);
    let soldier_rest = seed_soldier_rest_cells(world, map, &excluding);
    let fallback_slots = soldier_fallback_slots(map, target, 1, &non_commanded_used);
    let lost_gates = lost_gate_cells(world);
    let mut reachability = ReachabilityCache::default();
    let (goal, waypoints) = pick_soldier_slot(
        map,
        unit.team,
        start,
        target,
        &fallback_slots,
        &used_slots,
        &soldier_rest,
        &lost_gates,
        &mut reachability,
    )?;
    if !waypoints.is_empty() {
        world.entity_mut(entity).insert(MoveOrder {
            waypoints,
            next: 0,
            goal,
            map_revision: map.revision(),
            last_failed_replan: None,
            confine: None,
        });
    }
    Some(goal)
}

const SOLDIER_SPACING_SEARCH_RADIUS: i32 = 12;

fn is_player_soldier(unit: &Unit) -> bool {
    unit.team == TeamId(1) && matches!(unit.kind, UnitKind::Guard | UnitKind::Rifleman)
}

#[derive(Default)]
struct SoldierCommandState {
    used_slots: HashMap<GridPos, usize>,
    soldier_rest: HashSet<GridPos>,
    non_commanded_used: HashSet<GridPos>,
    fallback_slots: Vec<GridPos>,
    lost_gates: HashSet<GridPos>,
    fallback_routes: HashMap<UnitId, (GridPos, Vec<Vec2>)>,
    rejected: HashSet<UnitId>,
}

struct SoldierPlanInput {
    id: UnitId,
    start: GridPos,
    old_goal: Option<GridPos>,
    old_rest: GridPos,
}

/// Seeds reservations and resting cells once for a command, then preflights
/// any multi-soldier batch so every soldier's fallback cell is proven
/// reachable before final spaced goals are picked.
fn plan_soldier_command(
    world: &World,
    map: &GridMap,
    issuer: TeamId,
    units: &[UnitId],
    target: GridPos,
    reachability: &mut ReachabilityCache,
) -> SoldierCommandState {
    let command_units: HashSet<UnitId> = units.iter().copied().collect();
    let (used_slots, non_commanded_used) =
        seed_unit_command_reservations(world, map, issuer, &command_units);
    let mut state = SoldierCommandState {
        used_slots,
        non_commanded_used,
        ..Default::default()
    };
    if issuer != TeamId(1) {
        return state;
    }
    let mut inputs = Vec::new();
    for id in units {
        let Ok(entity) = owned_unit_entity(world, *id, issuer) else {
            continue;
        };
        let Some(unit) = world.get::<Unit>(entity).copied() else {
            continue;
        };
        if !is_player_soldier(&unit) {
            continue;
        }
        let Some(position) = world.get::<SimPosition>(entity).copied() else {
            continue;
        };
        let start = map.world_to_cell(position.current);
        let old_goal = world.get::<MoveOrder>(entity).map(|order| order.goal);
        inputs.push(SoldierPlanInput {
            id: *id,
            start,
            old_goal,
            old_rest: old_goal.unwrap_or(start),
        });
    }
    if inputs.is_empty() || !soldier_target_allowed(map, target) {
        return state;
    }
    state.soldier_rest = seed_soldier_rest_cells(world, map, &command_units);
    state.lost_gates = lost_gate_cells(world);
    state.fallback_slots =
        soldier_fallback_slots(map, target, units.len(), &state.non_commanded_used);
    // One soldier has no batch sibling whose refusal can invalidate its goal.
    if inputs.len() == 1 {
        return state;
    }

    // Hold each reachable fallback until its soldier's turn, and space around
    // rejected soldiers' preserved goals before assigning any final slots.
    for input in &inputs {
        release_slot(&mut state.used_slots, input.start);
        if let Some(goal) = input.old_goal {
            release_slot(&mut state.used_slots, goal);
        }
        let candidates = soldier_fallback_candidates(
            &state.fallback_slots,
            &state.used_slots,
            &state.lost_gates,
        );
        let mut route =
            pick_first_reachable_memoized(map, issuer, input.start, &candidates, reachability);
        if route.is_none() {
            let spaced = spaced_soldier_candidates(
                map,
                target,
                &state.used_slots,
                &state.soldier_rest,
                &state.lost_gates,
            );
            route = pick_first_reachable_memoized(map, issuer, input.start, &spaced, reachability);
        }
        if let Some(route) = route {
            reserve_slot(&mut state.used_slots, route.0);
            state.fallback_routes.insert(input.id, route);
        } else {
            reserve_slot(&mut state.used_slots, input.start);
            if let Some(goal) = input.old_goal {
                reserve_slot(&mut state.used_slots, goal);
            }
            state.soldier_rest.insert(input.old_rest);
            state.rejected.insert(input.id);
        }
    }
    state
}

#[allow(clippy::too_many_arguments)]
fn assign_player_soldier_slot(
    world: &mut World,
    map: &GridMap,
    issuer: TeamId,
    entity: Entity,
    id: UnitId,
    target: GridPos,
    state: &mut SoldierCommandState,
    reachability: &mut ReachabilityCache,
) -> Result<GridPos, RejectReason> {
    if state.rejected.contains(&id) || !soldier_target_allowed(map, target) {
        return Err(RejectReason::Unreachable);
    }
    let Some(position) = world.get::<SimPosition>(entity).copied() else {
        return Err(RejectReason::UnknownUnit);
    };
    let start = map.world_to_cell(position.current);
    let old_goal = world.get::<MoveOrder>(entity).map(|order| order.goal);
    let old_rest = old_goal.unwrap_or(start);
    let planned_fallback = state.fallback_routes.remove(&id);
    // A preflighted soldier already released its old reservations in the
    // batch plan, so only its fallback placeholder comes out here. Everyone
    // else tentatively releases its old reservations; if no replacement slot
    // is accepted below, restore them so a rejected unit keeps its place
    // reserved against the rest of the command.
    if let Some((placeholder, _)) = &planned_fallback {
        release_slot(&mut state.used_slots, *placeholder);
    } else {
        release_slot(&mut state.used_slots, start);
        if let Some(goal) = old_goal {
            release_slot(&mut state.used_slots, goal);
        }
    }
    let mut route = pick_soldier_slot(
        map,
        issuer,
        start,
        target,
        &state.fallback_slots,
        &state.used_slots,
        &state.soldier_rest,
        &state.lost_gates,
        reachability,
    );
    if route.is_none() {
        route = planned_fallback;
    }
    let Some((goal, waypoints)) = route else {
        reserve_slot(&mut state.used_slots, start);
        if let Some(goal) = old_goal {
            reserve_slot(&mut state.used_slots, goal);
        }
        state.soldier_rest.insert(old_rest);
        return Err(RejectReason::Unreachable);
    };
    reserve_slot(&mut state.used_slots, goal);
    state.soldier_rest.insert(goal);
    cancel_unit_activity(world, entity);
    if !waypoints.is_empty() {
        world.entity_mut(entity).insert(MoveOrder {
            waypoints,
            next: 0,
            goal,
            map_revision: map.revision(),
            last_failed_replan: None,
            confine: None,
        });
    }
    Ok(goal)
}

fn lost_gate_cells(world: &World) -> HashSet<GridPos> {
    world
        .get_resource::<LostGates>()
        .map(|lost| lost.0.iter().copied().collect())
        .unwrap_or_default()
}

fn soldier_target_allowed(map: &GridMap, target: GridPos) -> bool {
    map.is_walkable(target) || map.is_gate(target)
}

fn same_wall_side(target: GridPos, candidate: GridPos) -> bool {
    let interior = starting_wall_interior();
    let city = starting_city_area();
    if interior.contains(target) {
        interior.contains(candidate)
    } else if city.contains(target) {
        // Wall ring (including outer Gates): stay on the ring or inside, never outside.
        city.contains(candidate)
    } else {
        !city.contains(candidate)
    }
}

fn is_spaced_from_soldiers(cell: GridPos, soldier_rest: &HashSet<GridPos>) -> bool {
    for dy in -1..=1 {
        for dx in -1..=1 {
            if soldier_rest.contains(&GridPos::new(cell.x + dx, cell.y + dy)) {
                return false;
            }
        }
    }
    true
}

/// Seeds reference-counted reservations from every live unit's current cell
/// the issuer owns or can see, plus existing MoveOrder goals of units the
/// issuer owns. Candidate generation excludes only non-commanded reservations
/// so a commanded unit's own cell stays selectable until reassigned.
fn seed_unit_command_reservations(
    world: &World,
    map: &GridMap,
    issuer: TeamId,
    command_units: &HashSet<UnitId>,
) -> (HashMap<GridPos, usize>, HashSet<GridPos>) {
    let mut used_slots: HashMap<GridPos, usize> = HashMap::new();
    let mut non_commanded_used: HashSet<GridPos> = HashSet::new();
    let all_entities: Vec<Entity> = world
        .get_resource::<UnitIndex>()
        .map(|index| index.iter().map(|(_, entity)| *entity).collect())
        .unwrap_or_default();
    for entity in &all_entities {
        let unit_team = world.get::<Unit>(*entity).map(|unit| unit.team);
        let is_commanded = world
            .get::<Unit>(*entity)
            .map(|unit| command_units.contains(&unit.id))
            .unwrap_or(false);
        if let Some(position) = world.get::<SimPosition>(*entity) {
            let cell = map.world_to_cell(position.current);
            if unit_counts_as_occupancy(world, issuer, unit_team, cell) {
                reserve_slot(&mut used_slots, cell);
                if !is_commanded {
                    non_commanded_used.insert(cell);
                }
            }
        }
        if let Some(order) = world.get::<MoveOrder>(*entity)
            && move_goal_counts_as_occupancy(issuer, unit_team)
        {
            reserve_slot(&mut used_slots, order.goal);
            if !is_commanded {
                non_commanded_used.insert(order.goal);
            }
        }
    }
    (used_slots, non_commanded_used)
}

/// Seeds resting cells of friendly soldiers not in `excluding`: `MoveOrder.goal`
/// when walking, otherwise the current cell.
fn seed_soldier_rest_cells(
    world: &World,
    map: &GridMap,
    excluding: &HashSet<UnitId>,
) -> HashSet<GridPos> {
    let mut rest = HashSet::new();
    let Some(index) = world.get_resource::<UnitIndex>() else {
        return rest;
    };
    for (_, entity) in index.iter() {
        let Some(unit) = world.get::<Unit>(*entity) else {
            continue;
        };
        if !is_player_soldier(unit) || excluding.contains(&unit.id) {
            continue;
        }
        let cell = world
            .get::<MoveOrder>(*entity)
            .map(|order| order.goal)
            .or_else(|| {
                world
                    .get::<SimPosition>(*entity)
                    .map(|pos| map.world_to_cell(pos.current))
            });
        if let Some(cell) = cell {
            rest.insert(cell);
        }
    }
    rest
}

fn spaced_soldier_candidates(
    map: &GridMap,
    target: GridPos,
    used_slots: &HashMap<GridPos, usize>,
    soldier_rest: &HashSet<GridPos>,
    lost_gates: &HashSet<GridPos>,
) -> Vec<GridPos> {
    let mut candidates = Vec::new();
    let eligible = |cell: GridPos| {
        map.is_walkable(cell)
            && same_wall_side(target, cell)
            && !slot_taken(used_slots, &cell)
            && is_spaced_from_soldiers(cell, soldier_rest)
            && !lost_gates.contains(&cell)
    };
    if eligible(target) {
        candidates.push(target);
    }
    for radius in 1..=SOLDIER_SPACING_SEARCH_RADIUS {
        let min_x = target.x - radius;
        let max_x = target.x + radius;
        let min_y = target.y - radius;
        let max_y = target.y + radius;
        for y in min_y..=max_y {
            for x in min_x..=max_x {
                if x != min_x && x != max_x && y != min_y && y != max_y {
                    continue;
                }
                let cell = GridPos::new(x, y);
                if eligible(cell) {
                    candidates.push(cell);
                }
            }
        }
    }
    candidates
}

fn soldier_fallback_candidates(
    fallback_slots: &[GridPos],
    used_slots: &HashMap<GridPos, usize>,
    lost_gates: &HashSet<GridPos>,
) -> Vec<GridPos> {
    fallback_slots
        .iter()
        .copied()
        .filter(|slot| !slot_taken(used_slots, slot) && !lost_gates.contains(slot))
        .collect()
}

fn pick_first_reachable_memoized(
    map: &GridMap,
    team: TeamId,
    start: GridPos,
    candidates: &[GridPos],
    reachability: &mut ReachabilityCache,
) -> Option<(GridPos, Vec<Vec2>)> {
    if candidates.is_empty() {
        return None;
    }
    if let Some(component) = reachability.component_for(map, team, start) {
        let slot = candidates
            .iter()
            .copied()
            .find(|slot| component.contains(slot))?;
        let path = map.find_path(team, start, slot)?;
        return Some((slot, route_waypoints(map, path)));
    }
    let (&first, rest) = candidates.split_first()?;
    if let Some(path) = map.find_path(team, start, first) {
        return Some((first, route_waypoints(map, path)));
    }
    // Cache the exhausted start component even when `rest` is empty so a
    // second pass or later sibling answers in zero searches.
    let Some(&first_rest) = rest.first() else {
        let parents = map.reachable_until(team, start, |_| false);
        reachability.store(map, team, start, &parents);
        return None;
    };
    let mut first_rest_reachable = false;
    let parents = map.reachable_until(team, start, |pos| {
        if *pos == first_rest {
            first_rest_reachable = true;
        }
        first_rest_reachable
    });
    if !first_rest_reachable {
        reachability.store(map, team, start, &parents);
    }
    let slot = if first_rest_reachable {
        first_rest
    } else {
        rest.iter()
            .copied()
            .find(|slot| *slot == start || parents.contains_key(slot))?
    };
    let path = map.find_path(team, start, slot)?;
    Some((slot, route_waypoints(map, path)))
}

#[allow(clippy::too_many_arguments)]
fn pick_soldier_slot(
    map: &GridMap,
    team: TeamId,
    start: GridPos,
    target: GridPos,
    fallback_slots: &[GridPos],
    used_slots: &HashMap<GridPos, usize>,
    soldier_rest: &HashSet<GridPos>,
    lost_gates: &HashSet<GridPos>,
    reachability: &mut ReachabilityCache,
) -> Option<(GridPos, Vec<Vec2>)> {
    let spaced = spaced_soldier_candidates(map, target, used_slots, soldier_rest, lost_gates);
    if let Some(found) = pick_first_reachable_memoized(map, team, start, &spaced, reachability) {
        return Some(found);
    }
    let fallback = soldier_fallback_candidates(fallback_slots, used_slots, lost_gates);
    pick_first_reachable_memoized(map, team, start, &fallback, reachability)
}

/// Plans one unit's route toward `target` — the Move-command destination
/// generation and reservation seeding, so the plan cannot claim a cell
/// another live unit stands on or already has a `MoveOrder` goal for —
/// without mutating anything. Returns the assigned goal cell and its
/// waypoints, or `None` when no reachable free slot exists. Callers probe
/// reachability with this, then install through `assign_move_toward` or
/// their own `MoveOrder` insert.
fn plan_move_route(
    world: &World,
    map: &GridMap,
    entity: Entity,
    start: GridPos,
    target: GridPos,
    reachability: &mut ReachabilityCache,
) -> Option<(GridPos, Vec<Vec2>)> {
    if !map.is_walkable(target) {
        return None;
    }
    // Same privacy rule as the batch Move: only current cells the moving
    // unit's team owns or can see reserve, and only that team's own
    // MoveOrder goals — hidden units and foreign route intent never decide
    // the reachable-slot probe.
    let issuer = world.get::<Unit>(entity)?.team;
    let mut used_slots: HashMap<GridPos, usize> = HashMap::new();
    let entities: Vec<Entity> = world
        .get_resource::<UnitIndex>()
        .map(|index| index.iter().map(|(_, entity)| *entity).collect())
        .unwrap_or_default();
    for other in entities {
        if other == entity {
            continue;
        }
        let unit_team = world.get::<Unit>(other).map(|unit| unit.team);
        if let Some(position) = world.get::<SimPosition>(other) {
            let cell = map.world_to_cell(position.current);
            if unit_counts_as_occupancy(world, issuer, unit_team, cell) {
                reserve_slot(&mut used_slots, cell);
            }
        }
        if let Some(order) = world.get::<MoveOrder>(other)
            && move_goal_counts_as_occupancy(issuer, unit_team)
        {
            reserve_slot(&mut used_slots, order.goal);
        }
    }
    let reserved: HashSet<GridPos> = used_slots.keys().copied().collect();
    let candidates = destination_slots(map, target, 1, &reserved);
    let candidates: Vec<GridPos> =
        if let Some(component) = reachability.component_for(map, issuer, start) {
            // A complete component from an earlier unit in this batch answers
            // every candidate without searching. Keep destination order intact:
            // this filters known-unreachable cells, it never reorders the rest.
            candidates
                .into_iter()
                .filter(|slot| component.contains(slot))
                .collect()
        } else {
            candidates
        };
    let (&first, rest) = candidates.split_first()?;
    // The head candidate keeps the plain A* probe — a reachable
    // destination, the common command, never pays for a reachability flood.
    if let Some(path) = map.find_path(issuer, start, first) {
        return Some((first, route_waypoints(map, path)));
    }
    // Destination order picks the winner, so only the FIRST remaining
    // candidate can end the search early: a bounded flood that stops the
    // moment it pops that cell proves it reachable — nothing earlier in
    // the order can outrank it — and a unit already standing on it
    // resolves on the seed pop. If the flood exhausts instead, that
    // candidate is cut off and the returned parent map is the whole
    // reachable component, so membership answers every remaining
    // candidate at once; either way exactly one canonical A* rebuilds
    // the chosen slot's route, identical to the per-slot probe.
    let &first_rest = rest.first()?;
    let mut first_rest_reachable = false;
    let parents = map.reachable_until(issuer, start, |pos| {
        if *pos == first_rest {
            first_rest_reachable = true;
        }
        first_rest_reachable
    });
    if !first_rest_reachable {
        // The only stop condition missed, so the flood exhausted the whole
        // component. Later units starting inside it answer from membership.
        reachability.store(map, issuer, start, &parents);
    }
    let slot = if first_rest_reachable {
        first_rest
    } else {
        rest.iter()
            .copied()
            .find(|slot| *slot == start || parents.contains_key(slot))?
    };
    // Both branches proved `slot` reachable — the flood pop or the
    // exhausted component map — so the canonical A* must succeed and
    // yields the identical route the per-slot search installed.
    let path = map.find_path(issuer, start, slot)?;
    Some((slot, route_waypoints(map, path)))
}

fn route_waypoints(map: &GridMap, path: Vec<GridPos>) -> Vec<Vec2> {
    path.into_iter()
        .skip(1)
        .map(|cell| map.cell_center(cell))
        .collect()
}

/// Immediate-perimeter candidate generator for gather/build/drop-off tasking.
/// Returns at most `count` walkable, unreserved cells from the target
/// footprint's immediate perimeter and never scans a wider ring. Move keeps
/// its own `destination_slots` ring generation.
pub(crate) fn approach_slots(
    map: &GridMap,
    footprint: Footprint,
    used: &HashSet<GridPos>,
    count: usize,
) -> Vec<GridPos> {
    footprint
        .perimeter_cells()
        .into_iter()
        .filter(|cell| map.is_walkable(*cell) && !used.contains(cell))
        .take(count)
        .collect()
}

/// Reference-counted reservation for a destination cell. A cell shared by
/// several units (e.g. two units with the same existing goal) stays reserved
/// until every one of them releases it.
pub(crate) fn reserve_slot(used: &mut HashMap<GridPos, usize>, cell: GridPos) {
    *used.entry(cell).or_default() += 1;
}

/// Release one reference to a reserved cell, removing it entirely once the
/// last unit that claimed it has let go.
pub(crate) fn release_slot(used: &mut HashMap<GridPos, usize>, cell: GridPos) {
    if let Some(count) = used.get_mut(&cell) {
        *count = count.saturating_sub(1);
        if *count == 0 {
            used.remove(&cell);
        }
    }
}

fn slot_taken(used: &HashMap<GridPos, usize>, cell: &GridPos) -> bool {
    used.contains_key(cell)
}

pub(crate) fn destination_slots(
    map: &GridMap,
    target: GridPos,
    unit_count: usize,
    used_slots: &HashSet<GridPos>,
) -> Vec<GridPos> {
    destination_slots_where(map, target, unit_count, used_slots, |_| true)
}

fn soldier_fallback_slots(
    map: &GridMap,
    target: GridPos,
    unit_count: usize,
    used_slots: &HashSet<GridPos>,
) -> Vec<GridPos> {
    // Wrong-side cells must not consume the four candidates per unit.
    destination_slots_where(map, target, unit_count, used_slots, |cell| {
        same_wall_side(target, cell)
    })
}

fn destination_slots_where(
    map: &GridMap,
    target: GridPos,
    unit_count: usize,
    used_slots: &HashSet<GridPos>,
    keep: impl Fn(GridPos) -> bool,
) -> Vec<GridPos> {
    let desired = unit_count.max(1).saturating_mul(4);
    let mut slots = Vec::with_capacity(desired);
    if map.is_walkable(target) && !used_slots.contains(&target) && keep(target) {
        slots.push(target);
    }

    let max_radius = map.width().max(map.height());
    for radius in 1..=max_radius {
        let min_x = target.x - radius;
        let max_x = target.x + radius;
        let min_y = target.y - radius;
        let max_y = target.y + radius;

        for y in min_y..=max_y {
            for x in min_x..=max_x {
                if x != min_x && x != max_x && y != min_y && y != max_y {
                    continue;
                }
                let cell = GridPos::new(x, y);
                if map.is_walkable(cell) && !used_slots.contains(&cell) && keep(cell) {
                    slots.push(cell);
                    if slots.len() >= desired {
                        return slots;
                    }
                }
            }
        }
    }

    slots
}

#[cfg(test)]
mod tests;
