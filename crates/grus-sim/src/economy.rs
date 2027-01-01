//! Team stockpiles, worker task state, resource sources, drop-off contracts,
//! the single worker-cancellation helper, Gather assignment, and the
//! gather/carry/deposit fixed step.

use std::collections::{HashMap, HashSet};
use std::num::NonZeroU32;

use bevy::math::Vec2;
use bevy::prelude::{Component, Entity, Resource, World};

use crate::buildings::{BuildingIndex, worker_at_slot};
use crate::catalog::{BASE_GATHER_RATE, CARRY_LIMIT, Cost, ResourceKind, UnitKind};
use crate::combat::{CombatOrder, PursuitBlocked};
use crate::commands::{
    CommandResult, RejectReason, UnitIndex, approach_slots, owned_unit_entity, release_slot,
    reserve_slot,
};
use crate::ids::{BuildingId, ResourceId, TeamId, UnitId};
use crate::map::{Footprint, GridMap, GridPos, ReachabilityCache};
use crate::movement::{MoveOrder, SimPosition, Unit};
use crate::session::gameplay_active;
use crate::visibility::{explored_by, move_goal_counts_as_occupancy, unit_counts_as_occupancy};

/// Carried load of a worker. Invariant: never empty while `Holding`, never
/// mixes resource kinds, never holds zero.
#[derive(Component, Clone, Debug, Eq, PartialEq)]
pub enum Carry {
    Empty,
    Holding {
        kind: ResourceKind,
        amount: NonZeroU32,
    },
}

impl Carry {
    /// Carried units; zero when empty.
    pub fn amount_or_zero(&self) -> u32 {
        match self {
            Carry::Empty => 0,
            Carry::Holding { amount, .. } => amount.get(),
        }
    }
}

/// One gatherable node: a standalone 1×1 ration cache, salvage ruin, or
/// coal seam with a finite remaining amount.
#[derive(Component, Debug)]
pub struct ResourceSource {
    pub id: ResourceId,
    pub kind: ResourceKind,
    pub remaining: u32,
}

/// Stable lookup from `ResourceId` to its entity, mirroring `UnitIndex`. It
/// also remembers the kind of every source that ran dry, so a worker whose
/// source vanished knows what to look for next. The whole index is dropped
/// with the fixture, which clears that memory.
#[derive(Debug, Default, Resource)]
pub struct ResourceIndex {
    sources: HashMap<ResourceId, Entity>,
    depleted: HashMap<ResourceId, ResourceKind>,
}

impl ResourceIndex {
    pub fn entity(&self, id: ResourceId) -> Option<Entity> {
        self.sources.get(&id).copied()
    }

    pub fn iter(&self) -> impl Iterator<Item = (&ResourceId, &Entity)> {
        self.sources.iter()
    }

    pub(crate) fn insert(&mut self, id: ResourceId, entity: Entity) {
        self.sources.insert(id, entity);
    }

    #[cfg(test)]
    pub(crate) fn remove(&mut self, id: ResourceId) {
        self.sources.remove(&id);
    }

    /// Removes a source that ran dry and remembers its kind.
    fn remove_depleted(&mut self, id: ResourceId, kind: ResourceKind) {
        self.sources.remove(&id);
        self.depleted.insert(id, kind);
    }

    fn depleted_kind(&self, id: ResourceId) -> Option<ResourceKind> {
        self.depleted.get(&id).copied()
    }
}

/// Spawns one standalone finite source with a 1×1 blocked footprint and
/// registers it in the `ResourceIndex`. Shared by authored seeding and tests.
pub(crate) fn spawn_resource_source(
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

/// Per-worker fractional gather accumulator; whole resources transfer when
/// progress crosses 1.0.
#[derive(Component, Clone, Copy, Debug, Default, PartialEq)]
pub struct GatherProgress(pub f32);

/// Current activity of a worker. Arrival is positive: transitions happen when
/// the worker's cell equals the stored slot.
#[derive(Component, Clone, Debug, Eq, PartialEq)]
pub enum WorkerTask {
    Idle,
    ToSource {
        source: ResourceId,
        slot: GridPos,
    },
    Gathering {
        source: ResourceId,
    },
    ToDropoff {
        source: ResourceId,
        dropoff: BuildingId,
        slot: GridPos,
    },
    ToConstruction {
        building: BuildingId,
        slot: GridPos,
        /// Gathering source to return to after this construction job; kept
        /// across construction-to-construction transfers.
        resume: Option<ResourceId>,
    },
    Constructing {
        building: BuildingId,
        resume: Option<ResourceId>,
    },
}

/// The gathering source a worker should return to once its current job ends:
/// the source it gathers or walks to, or the resume remembered by a
/// construction task. `None` for an idle worker or a plain Move.
pub(crate) fn resume_source(world: &World, worker: Entity) -> Option<ResourceId> {
    match world.get::<WorkerTask>(worker)? {
        WorkerTask::ToSource { source, .. }
        | WorkerTask::Gathering { source }
        | WorkerTask::ToDropoff { source, .. } => Some(*source),
        WorkerTask::ToConstruction { resume, .. } | WorkerTask::Constructing { resume, .. } => {
            *resume
        }
        WorkerTask::Idle => None,
    }
}

/// One team's stock in the four currencies. `crystals` is stockpile surface
/// only for now: no gatherable source produces it and no catalogue price
/// charges it yet.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct ResourceStockpile {
    pub food: u32,
    pub scrap: u32,
    pub coal: u32,
    pub crystals: u32,
}

impl ResourceStockpile {
    /// Immutable affordability check over all four fields. Used by the
    /// read-only placement preview; mutates nothing.
    pub fn can_afford(&self, cost: Cost) -> bool {
        self.food >= cost.food
            && self.scrap >= cost.scrap
            && self.coal >= cost.coal
            && self.crystals >= cost.crystals
    }
    /// Atomic all-or-nothing deduction: compares every field first, then
    /// deducts all four once. A failure on any currency leaves every field
    /// unchanged, so a rejected spend can never partially charge.
    pub fn try_spend(&mut self, cost: Cost) -> bool {
        if !self.can_afford(cost) {
            return false;
        }
        self.food -= cost.food;
        self.scrap -= cost.scrap;
        self.coal -= cost.coal;
        self.crystals -= cost.crystals;
        true
    }
    /// Saturating single-kind credit — the one `ResourceKind`→currency
    /// match, shared by worker deposits and underground room output so
    /// neither can grow a second divergent copy. A huge credit pins the
    /// field at `u32::MAX` instead of overflowing.
    pub fn add(&mut self, kind: ResourceKind, amount: u32) {
        match kind {
            ResourceKind::Food => self.food = self.food.saturating_add(amount),
            ResourceKind::Scrap => self.scrap = self.scrap.saturating_add(amount),
            ResourceKind::Coal => self.coal = self.coal.saturating_add(amount),
        }
    }
}

#[derive(Clone, Debug)]
pub struct TeamState {
    pub stockpile: ResourceStockpile,
}

#[derive(Debug, Default, Resource)]
pub struct TeamEconomy(pub HashMap<TeamId, TeamState>);

impl TeamEconomy {
    pub fn insert_team(&mut self, team: TeamId, stockpile: ResourceStockpile) {
        self.0.insert(team, TeamState { stockpile });
    }
}

/// The one atomic stockpile spend every priced command shares: a missing
/// `TeamEconomy` or team entry refuses, and `ResourceStockpile::try_spend`
/// is itself all-or-nothing, so a rejected spend can never partially
/// charge.
pub(crate) fn try_spend(world: &mut World, team: TeamId, cost: Cost) -> bool {
    world
        .get_resource_mut::<TeamEconomy>()
        .map(|mut economy| {
            economy
                .0
                .get_mut(&team)
                .is_some_and(|state| state.stockpile.try_spend(cost))
        })
        .unwrap_or(false)
}

/// Marker on buildings that accept deposits; carries only team ownership.
#[derive(Component, Clone, Copy, Debug, Eq, PartialEq)]
pub struct Dropoff {
    pub team: TeamId,
}

/// The one unit-activity cleanup path: resets its gather progress, returns it
/// to `Idle`, and drops its route and any combat order. Construction
/// assignments are derived from live tasks, so the task change releases the
/// site on its own. Replacement commands cancel only after validating, and
/// rejected commands never reach this. `Carry` is never touched.
pub(crate) fn cancel_unit_activity(world: &mut World, entity: Entity) {
    world.entity_mut(entity).insert(WorkerTask::Idle);
    world.entity_mut(entity).insert(GatherProgress::default());
    world.entity_mut(entity).remove::<MoveOrder>();
    world.entity_mut(entity).remove::<CombatOrder>();
    world.entity_mut(entity).remove::<PursuitBlocked>();
}

/// Most recent route-failure reject per team, drained by the bridge into its
/// feedback channel (Team 1 only — a Team-2 AI worker's failure can never
/// surface as, or overwrite, the human player's feedback). One latest slot
/// per team. Lives in the sim so the cleanup helper stays Godot-free.
#[derive(Debug, Default, Resource)]
pub struct LastRouteReject(pub HashMap<TeamId, RejectReason>);

/// Terminal cleanup when a worker's required route becomes impossible: the
/// full `cancel_unit_activity` semantics (progress reset, order and combat
/// intent dropped, `Idle`) plus the
/// typed reject recorded for bridge feedback. `Carry` is never touched.
pub(crate) fn idle_worker_on_route_failure(
    world: &mut World,
    entity: Entity,
    reason: RejectReason,
) {
    // Capture the worker's team before cancellation touches the entity.
    let team = world.get::<Unit>(entity).map(|unit| unit.team);
    cancel_unit_activity(world, entity);
    if let Some(team) = team {
        world
            .get_resource_or_insert_with(LastRouteReject::default)
            .0
            .insert(team, reason);
    }
}

/// Narrow combat-destruction seam over the existing drop-off routing: a
/// worker whose drop-off was destroyed immediately tries another reachable
/// same-team drop-off, preserving `Carry` and the task's source; with no
/// route it takes the full idle cleanup (also preserving `Carry`) with typed
/// feedback. Returns whether a reroute was found.
pub(crate) fn reroute_dropoff_worker(
    world: &mut World,
    map: &GridMap,
    worker: Entity,
    source: ResourceId,
) -> bool {
    let used = seed_used_excluding(world, map, worker);
    match nearest_reachable_dropoff(world, map, worker, &used) {
        Ok((dropoff, slot, route)) => {
            // Same as every other ToDropoff installation: partial gather
            // progress never survives a task change.
            world.entity_mut(worker).insert(GatherProgress::default());
            world.entity_mut(worker).insert(WorkerTask::ToDropoff {
                source,
                dropoff,
                slot,
            });
            // The stale route toward the destroyed drop-off must not
            // survive an empty reroute: with the worker already standing on
            // the replacement slot, a lingering MoveOrder would walk it
            // away before the deposit lands.
            world.entity_mut(worker).remove::<MoveOrder>();
            if !route.is_empty() {
                world.entity_mut(worker).insert(MoveOrder {
                    waypoints: route,
                    next: 0,
                    goal: slot,
                    map_revision: map.revision(),
                    last_failed_replan: None,
                    confine: None,
                });
            }
            true
        }
        Err(reason) => {
            idle_worker_on_route_failure(world, worker, reason);
            false
        }
    }
}

/// The one idle-worker definition: Worker + `WorkerTask::Idle` + no
/// `MoveOrder`. Lifted from the bridge HUD so the HUD idle count reads the
/// same truth.
pub fn is_idle_worker(world: &World, entity: Entity) -> bool {
    world
        .get::<Unit>(entity)
        .is_some_and(|unit| unit.kind == UnitKind::Worker)
        && world.get::<WorkerTask>(entity) == Some(&WorkerTask::Idle)
        && world.get::<MoveOrder>(entity).is_none()
}

/// Stable-ID-sorted idle workers of one team; consumed by the bridge HUD.
pub fn idle_worker_ids(world: &World, team: TeamId) -> Vec<UnitId> {
    let mut ids: Vec<UnitId> = world
        .get_resource::<UnitIndex>()
        .map(|index| {
            index
                .iter()
                .filter_map(|(id, entity)| {
                    (world.get::<Unit>(*entity)?.team == team && is_idle_worker(world, *entity))
                        .then_some(*id)
                })
                .collect()
        })
        .unwrap_or_default();
    ids.sort_unstable();
    ids
}

/// Seeds the fog-aware reference-counted reservations every assignment batch
/// shares: each live unit's current cell the issuer owns or can see, plus
/// every own unit's `MoveOrder` goal — a foreign goal is unobservable intent
/// and never reserves. Units in `excluded` reserve nothing. Seed once per
/// issuer batch, after any bulk position/task changes.
pub(crate) fn seed_assignment_reservations(
    world: &World,
    map: &GridMap,
    issuer: TeamId,
    excluded: &[Entity],
) -> HashMap<GridPos, usize> {
    let mut used = HashMap::new();
    let entities: Vec<Entity> = world
        .get_resource::<UnitIndex>()
        .map(|index| index.iter().map(|(_, entity)| *entity).collect())
        .unwrap_or_default();
    for entity in entities {
        if excluded.contains(&entity) {
            continue;
        }
        let unit_team = world.get::<Unit>(entity).map(|unit| unit.team);
        if let Some(position) = world.get::<SimPosition>(entity) {
            let cell = map.world_to_cell(position.current);
            if unit_counts_as_occupancy(world, issuer, unit_team, cell) {
                reserve_slot(&mut used, cell);
            }
        }
        if let Some(order) = world.get::<MoveOrder>(entity)
            && move_goal_counts_as_occupancy(issuer, unit_team)
        {
            reserve_slot(&mut used, order.goal);
        }
    }
    used
}

/// Applies an accepted `Gather`: validates source knowledge, then owned
/// workers and shared reservation state; then assigns unique
/// immediate-perimeter slots.
/// A worker carrying resources routes to a reachable same-team Dropoff
/// first (depositing) and only then to the requested source, so Carry never
/// mixes kinds. Validation precedes any cancellation: a rejected worker
/// keeps its old task and order.
///
/// Fog privacy: an id the issuer does not know — an unexplored standalone
/// source — answers `SourceMissing` exactly like an absent id, so probing
/// ids can never enumerate hidden sources or watch a hidden source deplete.
pub(crate) fn apply_gather(
    world: &mut World,
    map: &mut GridMap,
    issuer: TeamId,
    mut workers: Vec<UnitId>,
    source: ResourceId,
) -> CommandResult {
    workers.sort_unstable();
    workers.dedup();
    let mut outcome = CommandResult::default();

    let Some(source_entity) = world
        .get_resource::<ResourceIndex>()
        .and_then(|index| index.entity(source))
    else {
        outcome.reject = Some(RejectReason::SourceMissing);
        return outcome;
    };
    let footprint = world
        .get::<Footprint>(source_entity)
        .copied()
        .expect("registered resource source footprint");
    // Knowledge gate, called unconditionally (the predicate passes through
    // when no VisibilityMap exists, so pure-sim full information is kept):
    // standalone sources are known once their cell was explored and stay
    // known after vision is lost.
    if !explored_by(world, issuer, footprint) {
        // Unknown and absent ids share one reject: distinct codes would let
        // a caller probe ids to count hidden sources.
        outcome.reject = Some(RejectReason::SourceMissing);
        return outcome;
    }

    // Same reservation seam as Move and building placement: seed every live
    // unit's current cell the issuer owns or can see, plus own units'
    // MoveOrder goals — a foreign goal is unobservable intent and never
    // reserves. A commanded worker's own current cell and old goal are
    // released only while it is being reassigned — and restored if the
    // reassignment fails — so rejected siblings never free a cell they
    // still hold. A hidden unit reserves nothing: its position must not
    // leak through a gather reject, the collision is resolved physically
    // instead.
    let mut used = seed_assignment_reservations(world, map, issuer, &[]);
    // One batch memo: a source that is unreachable from the first worker is
    // answered for every later worker in the same component without another
    // flood.
    let mut reachability = ReachabilityCache::default();

    for id in workers {
        let entity = match owned_unit_entity(world, id, issuer) {
            Ok(entity) => entity,
            Err(reason) => {
                outcome.rejected_units.push((id, reason));
                continue;
            }
        };
        if !world
            .get::<Unit>(entity)
            .is_some_and(|unit| unit.kind == UnitKind::Worker)
        {
            outcome.rejected_units.push((id, RejectReason::NotWorker));
            continue;
        }
        let Some(position) = world.get::<SimPosition>(entity).copied() else {
            outcome.rejected_units.push((id, RejectReason::UnknownUnit));
            continue;
        };
        let start = map.world_to_cell(position.current);
        let old_goal = world.get::<MoveOrder>(entity).map(|order| order.goal);
        release_slot(&mut used, start);
        if let Some(goal) = old_goal {
            release_slot(&mut used, goal);
        }

        let holding = world
            .get::<Carry>(entity)
            .is_some_and(|carry| carry.amount_or_zero() > 0);
        let assignment: Result<(WorkerTask, GridPos, Vec<Vec2>), RejectReason> = if holding {
            nearest_reachable_dropoff(world, map, entity, &used).map(|(dropoff, slot, route)| {
                (
                    WorkerTask::ToDropoff {
                        source,
                        dropoff,
                        slot,
                    },
                    slot,
                    route,
                )
            })
        } else {
            let keys: HashSet<GridPos> = used.keys().copied().collect();
            let candidates =
                approach_slots(map, footprint, &keys, footprint.perimeter_cells().len());
            // Same cut-off guard as route_to_source: an empty candidate list
            // reads as "full" only while some perimeter cell stays walkable.
            if candidates.is_empty() && !has_walkable_perimeter(map, footprint) {
                Err(RejectReason::Unreachable)
            } else {
                pick_reachable_slot_memoized(map, issuer, start, &candidates, &mut reachability)
                    .map(|(slot, route)| (WorkerTask::ToSource { source, slot }, slot, route))
            }
        };

        let (task, slot, route) = match assignment {
            Ok(assignment) => assignment,
            Err(reason) => {
                reserve_slot(&mut used, start);
                if let Some(goal) = old_goal {
                    reserve_slot(&mut used, goal);
                }
                outcome.rejected_units.push((id, reason));
                continue;
            }
        };

        // Fully validated: cancel the old activity before installing the
        // gather task.
        cancel_unit_activity(world, entity);
        world.entity_mut(entity).insert(task);
        if !route.is_empty() {
            world.entity_mut(entity).insert(MoveOrder {
                waypoints: route,
                next: 0,
                goal: slot,
                map_revision: map.revision(),
                last_failed_replan: None,
                confine: None,
            });
        }
        reserve_slot(&mut used, slot);
        outcome.accepted_units.push(id);
    }

    outcome
}

/// Picks the worker's slot: the first reachable walkable cell on the given
/// candidates list, with its route waypoints. `Err(Crowded)` when no candidate
/// slots exist at all, `Err(Unreachable)` when none of them is pathable.
/// One-shot callers cannot reuse a batch memo, so a single legal goal that
/// misses the fast path returns without the cache-fill flood; results and
/// candidate order are identical to the memo-bearing helper.
pub(crate) fn pick_reachable_slot(
    map: &GridMap,
    team: TeamId,
    start: GridPos,
    candidates: &[GridPos],
) -> Result<(GridPos, Vec<Vec2>), RejectReason> {
    pick_reachable_slot_inner(map, team, start, candidates, None, None)
}

/// Picks the first reachable candidate in the caller's deterministic order
/// with a batch memo. The common case — the first ranked candidate has a
/// route — keeps a plain A* that stops at its goal, so an isolated
/// lower-ranked slot can never stall a successful route. Only a failed first
/// route runs one reachability flood for the remaining candidates; it stops at
/// the first unresolved ranked candidate. A fully exhausted component is
/// memoized — including when the only legal candidate was the fast-path
/// miss — so every later worker in the same component of the batch answers
/// without a search. Same-team Gate passage and the candidate order are
/// unchanged (the flood uses `is_traversable_for` and only decides, never
/// reorders).
pub(crate) fn pick_reachable_slot_memoized(
    map: &GridMap,
    team: TeamId,
    start: GridPos,
    candidates: &[GridPos],
    memo: &mut ReachabilityCache,
) -> Result<(GridPos, Vec<Vec2>), RejectReason> {
    pick_reachable_slot_inner(map, team, start, candidates, None, Some(memo))
}

/// The memoized picker restricted to `area` (a `None` area is the unconfined
/// picker): the fast path, flood and memoized component all stay inside it.
pub(crate) fn pick_reachable_slot_memoized_within(
    map: &GridMap,
    team: TeamId,
    start: GridPos,
    candidates: &[GridPos],
    area: Option<Footprint>,
    memo: &mut ReachabilityCache,
) -> Result<(GridPos, Vec<Vec2>), RejectReason> {
    pick_reachable_slot_inner(map, team, start, candidates, area, Some(memo))
}

/// The shared body. `memo` is `None` for one-shot callers that cannot reuse a
/// cache: they skip only the exhausted-component store and, with it, a
/// single-goal miss's extra flood. Selection, ordering and rejects are the
/// same either way.
fn pick_reachable_slot_inner(
    map: &GridMap,
    team: TeamId,
    start: GridPos,
    candidates: &[GridPos],
    area: Option<Footprint>,
    mut memo: Option<&mut ReachabilityCache>,
) -> Result<(GridPos, Vec<Vec2>), RejectReason> {
    if candidates.is_empty() {
        return Err(RejectReason::Crowded);
    }
    if !map.is_traversable_for(team, start) {
        return Err(RejectReason::Unreachable);
    }
    if let Some(area) = area
        && !area.contains(start)
    {
        return Err(RejectReason::Unreachable);
    }
    let waypoints = |path: Vec<GridPos>| -> Vec<Vec2> {
        path.into_iter()
            .skip(1)
            .map(|cell| map.cell_center(cell))
            .collect()
    };
    // A memoized component proves every candidate outside it unreachable, so
    // only the candidates inside it (and the start itself) need a route. This
    // preserves the caller's order: skipped candidates are known failures.
    let memoized = memo
        .as_deref()
        .and_then(|cache| cache.component_for(map, team, start));
    let reachable: Vec<GridPos> = if let Some(component) = memoized {
        let candidates: Vec<GridPos> = candidates
            .iter()
            .copied()
            .filter(|slot| component.contains(slot))
            .collect();
        if candidates.is_empty() {
            return Err(RejectReason::Unreachable);
        }
        candidates
    } else {
        candidates.to_vec()
    };

    // Fast path: the first ranked candidate. A reachable nearest slot is the
    // common case and must not pay for a lower-ranked disconnected corner.
    let (first, rest) = reachable.split_first().expect("candidates are nonempty");
    if map.is_walkable(*first)
        && let Some(path) = map.find_path_within(team, start, *first, area)
    {
        return Ok((*first, waypoints(path)));
    }
    // The first candidate has no route (or is not a legal goal): one flood
    // answers every remaining candidate. Stop at the first ranked legal one so
    // an isolated lower-ranked cell cannot stall a usable earlier route; the
    // flood only exhausts when that candidate is unreachable too.
    let Some(target) = rest.iter().copied().find(|slot| map.is_walkable(*slot)) else {
        // No legal candidate remains after the fast-path miss. A batch caller
        // exhausts and memoizes the component so later workers do not repeat
        // the traversal; a one-shot caller cannot reuse it and skips the
        // flood.
        if memoized.is_none()
            && let Some(cache) = memo.as_deref_mut()
        {
            let parents = map.reachable_until_within(team, start, area, |_| false);
            cache.store(map, team, start, &parents);
        }
        return Err(RejectReason::Unreachable);
    };
    let parents = map.reachable_until_within(team, start, area, |cell| *cell == target);
    if target == start || parents.contains_key(&target) {
        let path = map
            .flood_path(start, &parents, target)
            .ok_or(RejectReason::Unreachable)?;
        return Ok((target, waypoints(path)));
    }
    // Exhausted: every cell reachable from `start` is in `parents`, so the
    // remaining candidates answer in rank order. The component is genuinely
    // complete and safe to memoize even when a later-ranked candidate won.
    let found = rest.iter().copied().find_map(|slot| {
        if !map.is_walkable(slot) || (slot != start && !parents.contains_key(&slot)) {
            return None;
        }
        map.flood_path(start, &parents, slot)
            .map(|path| (slot, waypoints(path)))
    });
    if let Some(cache) = memo {
        cache.store(map, team, start, &parents);
    }
    found.ok_or(RejectReason::Unreachable)
}

/// Picks the nearest same-team Dropoff by straight-line distance to the
/// footprint's geometric center whose immediate perimeter still has a free,
/// reachable slot. Runs once per decision point (command acceptance, full
/// carry, depletion) — never per simulation tick.
fn nearest_reachable_dropoff(
    world: &World,
    map: &GridMap,
    worker: Entity,
    used: &HashMap<GridPos, usize>,
) -> Result<(BuildingId, GridPos, Vec<Vec2>), RejectReason> {
    let position = world
        .get::<SimPosition>(worker)
        .ok_or(RejectReason::UnknownUnit)?;
    let start = map.world_to_cell(position.current);
    let team = world
        .get::<Unit>(worker)
        .map(|unit| unit.team)
        .ok_or(RejectReason::UnknownUnit)?;

    let mut dropoffs: Vec<(BuildingId, Footprint, f32)> = world
        .get_resource::<BuildingIndex>()
        .map(|index| {
            index
                .iter()
                .filter_map(|(id, entity)| {
                    if world.get::<Dropoff>(*entity)?.team != team {
                        return None;
                    }
                    let footprint = *world.get::<Footprint>(*entity)?;
                    Some((
                        *id,
                        footprint,
                        position.current.distance_squared(footprint.center()),
                    ))
                })
                .collect()
        })
        .unwrap_or_default();
    // BuildingIndex iterates in arbitrary HashMap order; distance ties must
    // still resolve deterministically, so the lower BuildingId wins them.
    dropoffs.sort_by(|a, b| a.2.total_cmp(&b.2).then_with(|| a.0.cmp(&b.0)));

    let keys: HashSet<GridPos> = used.keys().copied().collect();
    let mut any_free_slot = false;
    for (id, footprint, _) in dropoffs {
        for slot in approach_slots(map, footprint, &keys, footprint.perimeter_cells().len()) {
            any_free_slot = true;
            if let Some(path) = map.find_path(team, start, slot) {
                let route = path
                    .into_iter()
                    .skip(1)
                    .map(|cell| map.cell_center(cell))
                    .collect();
                return Ok((id, slot, route));
            }
        }
    }
    Err(if any_free_slot {
        RejectReason::Unreachable
    } else {
        RejectReason::Crowded
    })
}

/// Advances the gather/carry/deposit loop one fixed tick. Arrival is positive:
/// workers transition when their current cell equals the stored slot. A worker
/// leaving the gathering phase (full carry, depleted source, or vanished
/// source) banks no partial progress and routes once to the nearest reachable
/// same-team Dropoff. Stockpiles change only on deposit at the stored drop-off
/// slot.
pub fn step_economy(world: &mut World, map: &mut GridMap, seconds: f32) {
    if !gameplay_active(world) {
        return;
    }
    let mut source_arrivals: Vec<(Entity, ResourceId)> = Vec::new();
    let mut dropoff_arrivals: Vec<(Entity, ResourceId)> = Vec::new();
    {
        let mut query = world.query::<(Entity, &WorkerTask, &SimPosition)>();
        for (entity, task, position) in query.iter(world) {
            match task {
                WorkerTask::ToSource { source, slot } if worker_at_slot(position, *slot) => {
                    source_arrivals.push((entity, *source));
                }
                WorkerTask::ToDropoff { source, slot, .. } if worker_at_slot(position, *slot) => {
                    dropoff_arrivals.push((entity, *source));
                }
                _ => {}
            }
        }
    }

    for (entity, source) in source_arrivals {
        let exists = world
            .get_resource::<ResourceIndex>()
            .is_some_and(|index| index.entity(source).is_some());
        // Arrival is cell-based while the order completes at the cell
        // centre; drop the finished leg so the worker does not keep walking
        // to the waypoint past its slot.
        world.entity_mut(entity).remove::<MoveOrder>();
        if exists {
            world
                .entity_mut(entity)
                .insert(WorkerTask::Gathering { source });
        } else if move_on_to_next_source(world, map, entity, source).is_err() {
            world.entity_mut(entity).insert(WorkerTask::Idle);
        }
    }

    for (entity, source) in dropoff_arrivals {
        deposit_carry(world, entity);
        route_or_move_on_to_source(world, map, entity, source);
    }

    let mut gatherers: Vec<(Entity, ResourceId, Carry)> = Vec::new();
    {
        let mut query = world.query::<(Entity, &WorkerTask, &Carry)>();
        for (entity, task, carry) in query.iter(world) {
            if let WorkerTask::Gathering { source } = task {
                gatherers.push((entity, *source, carry.clone()));
            }
        }
    }
    for (entity, source, carry) in gatherers {
        let source_entity = world
            .get_resource::<ResourceIndex>()
            .and_then(|index| index.entity(source));
        let Some(source_entity) = source_entity else {
            leave_gathering(world, map, entity, source, carry);
            continue;
        };

        // Adjacency gate: gathering advances only while the worker stands
        // on the source's immediate perimeter. A worker teleported off by a
        // later building placement (or any other position jump) must walk
        // back instead of gathering from afar; partial progress is not
        // banked across the re-route.
        let adjacent = |world: &World| {
            world
                .get::<Footprint>(source_entity)
                .zip(world.get::<SimPosition>(entity))
                .is_some_and(|(footprint, position)| {
                    footprint.is_immediately_adjacent(map.world_to_cell(position.current))
                })
        };
        if !adjacent(world) {
            world.entity_mut(entity).insert(GatherProgress::default());
            route_or_move_on_to_source(world, map, entity, source);
            continue;
        }

        // Read phase: current progress, carry, and source state.
        let (progress, remaining, kind) = match (
            world.get::<GatherProgress>(entity).map(|state| state.0),
            world
                .get::<ResourceSource>(source_entity)
                .map(|state| (state.remaining, state.kind)),
        ) {
            (Some(progress), Some((remaining, kind))) => (progress, remaining, kind),
            _ => {
                leave_gathering(world, map, entity, source, carry);
                continue;
            }
        };

        let mut progress = progress + BASE_GATHER_RATE * seconds;
        let whole = progress.floor() as u32;
        let carry_space = CARRY_LIMIT - carry.amount_or_zero();
        let transferred = whole.min(carry_space).min(remaining);

        let mut carried = carry;
        if transferred > 0 {
            carried = match carried {
                Carry::Empty => Carry::Holding {
                    kind,
                    amount: NonZeroU32::new(transferred).expect("transferred is positive"),
                },
                Carry::Holding { kind, amount } => Carry::Holding {
                    kind,
                    amount: NonZeroU32::new(amount.get() + transferred)
                        .expect("carry stays positive"),
                },
            };
            progress -= transferred as f32;
        }
        let depleted = transferred >= remaining;

        // Write phase: progress, carry, and remaining all move together.
        if let Some(mut state) = world.get_mut::<GatherProgress>(entity) {
            state.0 = progress;
        }
        if transferred > 0 {
            if let Some(mut state) = world.get_mut::<Carry>(entity) {
                *state = carried.clone();
            }
            if let Some(mut state) = world.get_mut::<ResourceSource>(source_entity) {
                state.remaining = remaining - transferred;
            }
        }

        if depleted {
            deplete_source(world, map, source_entity);
        }

        let carried_now = world.get::<Carry>(entity).cloned().unwrap_or(Carry::Empty);
        if depleted || carried_now.amount_or_zero() >= CARRY_LIMIT {
            leave_gathering(world, map, entity, source, carried_now);
        }
    }
}

/// Leaves the active gathering phase: partial progress is not banked. A worker
/// still holding resources routes once to the nearest reachable same-team
/// Dropoff; with nothing to deliver it idles. A failed route search never
/// loops A* per tick — the worker idles instead.
fn leave_gathering(
    world: &mut World,
    map: &mut GridMap,
    worker: Entity,
    source: ResourceId,
    carry: Carry,
) {
    world.entity_mut(worker).insert(GatherProgress::default());
    if carry.amount_or_zero() == 0 {
        world.entity_mut(worker).remove::<MoveOrder>();
        if move_on_to_next_source(world, map, worker, source).is_err() {
            world.entity_mut(worker).insert(WorkerTask::Idle);
        }
        return;
    }
    reroute_dropoff_worker(world, map, worker, source);
}

/// Routes a returning or displaced worker back to `source`, or moves it on to
/// the nearest explored reachable deposit of the same kind with room. When
/// nothing qualifies, a merely full deposit (its own or any explored
/// alternative) idles silently without `LastRouteReject`; otherwise the
/// existing route-failure warning is recorded.
fn route_or_move_on_to_source(
    world: &mut World,
    map: &GridMap,
    worker: Entity,
    source: ResourceId,
) {
    match route_back_to_source(world, map, worker, source) {
        Ok((slot, route)) => {
            install_source_task(world, map, worker, source, slot, &route);
        }
        Err(primary_reason) => match move_on_to_next_source(world, map, worker, source) {
            Ok(()) => {}
            Err(fallback_reason) => {
                if primary_reason == RejectReason::Crowded
                    || fallback_reason == RejectReason::Crowded
                {
                    cancel_unit_activity(world, worker);
                } else {
                    idle_worker_on_route_failure(world, worker, primary_reason);
                }
            }
        },
    }
}

/// A worker whose source ran dry or cannot be re-entered walks on to the
/// nearest explored source of the same kind with a free slot that it can
/// reach, instead of idling. Runs once per decision point — never per tick.
/// Returns `Err(Crowded)` when at least one eligible alternative was only
/// full, or `Err(Unreachable)` otherwise.
fn move_on_to_next_source(
    world: &mut World,
    map: &GridMap,
    worker: Entity,
    current: ResourceId,
) -> Result<(), RejectReason> {
    let used = seed_used_excluding(world, map, worker);
    let (source, slot, route) = pick_next_source(world, map, worker, current, &used)?;
    install_source_task(world, map, worker, source, slot, &route);
    Ok(())
}

fn has_walkable_perimeter(map: &GridMap, footprint: Footprint) -> bool {
    footprint
        .perimeter_cells()
        .into_iter()
        .any(|cell| map.is_walkable(cell))
}

/// Nearest explored source (other than `current`) of `current`'s kind — read
/// from either the live deposit or its depletion record — that the worker can
/// reach, with a free immediate-perimeter slot under the supplied
/// reservations. Exact distance ties break on `ResourceId`. Reports
/// `Err(Crowded)` when any eligible alternative was only full, and
/// `Err(Unreachable)` otherwise.
fn pick_next_source(
    world: &World,
    map: &GridMap,
    worker: Entity,
    current: ResourceId,
    used: &HashMap<GridPos, usize>,
) -> Result<(ResourceId, GridPos, Vec<Vec2>), RejectReason> {
    let index = world
        .get_resource::<ResourceIndex>()
        .ok_or(RejectReason::Unreachable)?;
    let kind = index
        .entity(current)
        .and_then(|entity| world.get::<ResourceSource>(entity))
        .map(|source| source.kind)
        .or_else(|| index.depleted_kind(current))
        .ok_or(RejectReason::Unreachable)?;
    let team = world
        .get::<Unit>(worker)
        .map(|unit| unit.team)
        .ok_or(RejectReason::UnknownUnit)?;
    let position = world
        .get::<SimPosition>(worker)
        .map(|state| state.current)
        .ok_or(RejectReason::UnknownUnit)?;
    let start = map.world_to_cell(position);

    let mut candidates: Vec<(f32, ResourceId, Footprint)> = Vec::new();
    for (id, entity) in index.iter() {
        if *id == current {
            continue;
        }
        let (Some(source), Some(footprint)) = (
            world.get::<ResourceSource>(*entity),
            world.get::<Footprint>(*entity).copied(),
        ) else {
            continue;
        };
        if source.kind != kind || source.remaining == 0 || !explored_by(world, team, footprint) {
            continue;
        }
        let Some(&cell) = footprint.cells().first() else {
            continue;
        };
        let distance = map.cell_center(cell).distance_squared(position);
        candidates.push((distance, *id, footprint));
    }
    candidates.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)));

    let keys: HashSet<GridPos> = used.keys().copied().collect();
    let mut reachability = ReachabilityCache::default();
    let mut saw_crowded = false;
    for (_, source, footprint) in candidates {
        let walkable_perimeter = has_walkable_perimeter(map, footprint);
        let slots = approach_slots(map, footprint, &keys, footprint.perimeter_cells().len());
        match pick_reachable_slot_memoized(map, team, start, &slots, &mut reachability) {
            Ok((slot, route)) => return Ok((source, slot, route)),
            Err(RejectReason::Crowded) if walkable_perimeter => saw_crowded = true,
            Err(_) => {}
        }
    }
    Err(if saw_crowded {
        RejectReason::Crowded
    } else {
        RejectReason::Unreachable
    })
}

/// Installs a `ToSource` task and its route, resetting partial gather
/// progress. An empty route removes any stale order so the worker does not
/// walk away from the slot it already stands on.
fn install_source_task(
    world: &mut World,
    map: &GridMap,
    worker: Entity,
    source: ResourceId,
    slot: GridPos,
    route: &[Vec2],
) {
    world.entity_mut(worker).insert((
        WorkerTask::ToSource { source, slot },
        GatherProgress::default(),
    ));
    world.entity_mut(worker).remove::<MoveOrder>();
    if !route.is_empty() {
        world.entity_mut(worker).insert(MoveOrder {
            waypoints: route.to_vec(),
            next: 0,
            goal: slot,
            map_revision: map.revision(),
            last_failed_replan: None,
            confine: None,
        });
    }
}

/// Routes a worker that just deposited back to its requested source, if the
/// source still exists and a reachable immediate-perimeter slot is free.
fn route_back_to_source(
    world: &World,
    map: &GridMap,
    worker: Entity,
    source: ResourceId,
) -> Result<(GridPos, Vec<Vec2>), RejectReason> {
    let used = seed_used_excluding(world, map, worker);
    route_to_source(world, map, worker, source, &used)
}

/// Routes a worker to a free reachable immediate-perimeter slot of `source`
/// using the supplied reservations. Mutates nothing; the caller installs.
fn route_to_source(
    world: &World,
    map: &GridMap,
    worker: Entity,
    source: ResourceId,
    used: &HashMap<GridPos, usize>,
) -> Result<(GridPos, Vec<Vec2>), RejectReason> {
    let source_entity = world
        .get_resource::<ResourceIndex>()
        .and_then(|index| index.entity(source))
        .ok_or(RejectReason::Unreachable)?;
    let footprint = world
        .get::<Footprint>(source_entity)
        .copied()
        .ok_or(RejectReason::Unreachable)?;
    let position = world
        .get::<SimPosition>(worker)
        .ok_or(RejectReason::Unreachable)?;
    let start = map.world_to_cell(position.current);
    let keys: HashSet<GridPos> = used.keys().copied().collect();
    let candidates = approach_slots(map, footprint, &keys, footprint.perimeter_cells().len());
    if candidates.is_empty() && !has_walkable_perimeter(map, footprint) {
        return Err(RejectReason::Unreachable);
    }
    let team = world
        .get::<Unit>(worker)
        .map(|unit| unit.team)
        .ok_or(RejectReason::UnknownUnit)?;
    pick_reachable_slot(map, team, start, &candidates)
}

/// Routes a released builder back to its remembered gathering source using the
/// supplied batch reservations. The worker must already be unassigned; on
/// failure it stays `Idle` with its `Carry` preserved and no route feedback.
/// Live source: carrying workers visit an own drop-off first, empty-handed
/// workers walk to the source itself. A known-depleted source follows the
/// existing same-kind fallback (drop-off first while carrying). A missing
/// depletion record, inaccessible target, or no reachable drop-off returns
/// false.
pub(crate) fn return_worker_to_source(
    world: &mut World,
    map: &GridMap,
    worker: Entity,
    source: ResourceId,
    used: &mut HashMap<GridPos, usize>,
) -> bool {
    let Some(position) = world.get::<SimPosition>(worker).map(|state| state.current) else {
        return false;
    };
    let start = map.world_to_cell(position);
    let old_goal = world.get::<MoveOrder>(worker).map(|order| order.goal);
    release_slot(used, start);
    if let Some(goal) = old_goal {
        release_slot(used, goal);
    }

    let carrying = world
        .get::<Carry>(worker)
        .is_some_and(|carry| carry.amount_or_zero() > 0);
    let depleted_kind = world
        .get_resource::<ResourceIndex>()
        .and_then(|index| index.depleted_kind(source));
    let plan: Option<(WorkerTask, GridPos, Vec<Vec2>)> = if world
        .get_resource::<ResourceIndex>()
        .is_some_and(|index| index.entity(source).is_some())
    {
        if carrying {
            nearest_reachable_dropoff(world, map, worker, used)
                .ok()
                .map(|(dropoff, slot, route)| {
                    (
                        WorkerTask::ToDropoff {
                            source,
                            dropoff,
                            slot,
                        },
                        slot,
                        route,
                    )
                })
        } else {
            route_to_source(world, map, worker, source, used)
                .map(|(slot, route)| (WorkerTask::ToSource { source, slot }, slot, route))
                .or_else(|_| {
                    pick_next_source(world, map, worker, source, used).map(|(next, slot, route)| {
                        (WorkerTask::ToSource { source: next, slot }, slot, route)
                    })
                })
                .ok()
        }
    } else if depleted_kind.is_some() {
        if carrying {
            // Deposit first, then the existing post-deposit same-kind fallback
            // runs in `step_economy`.
            nearest_reachable_dropoff(world, map, worker, used)
                .ok()
                .map(|(dropoff, slot, route)| {
                    (
                        WorkerTask::ToDropoff {
                            source,
                            dropoff,
                            slot,
                        },
                        slot,
                        route,
                    )
                })
        } else {
            pick_next_source(world, map, worker, source, used)
                .ok()
                .map(|(next, slot, route)| {
                    (WorkerTask::ToSource { source: next, slot }, slot, route)
                })
        }
    } else {
        // A source the index never knew has no remembered kind to fall back to.
        None
    };

    let Some((task, slot, route)) = plan else {
        reserve_slot(used, start);
        if let Some(goal) = old_goal {
            reserve_slot(used, goal);
        }
        return false;
    };
    world.entity_mut(worker).remove::<MoveOrder>();
    match task {
        WorkerTask::ToSource { source, slot } => {
            install_source_task(world, map, worker, source, slot, &route);
        }
        WorkerTask::ToDropoff {
            source,
            dropoff,
            slot,
        } => {
            world.entity_mut(worker).insert(GatherProgress::default());
            world.entity_mut(worker).insert(WorkerTask::ToDropoff {
                source,
                dropoff,
                slot,
            });
            if !route.is_empty() {
                world.entity_mut(worker).insert(MoveOrder {
                    waypoints: route.clone(),
                    next: 0,
                    goal: slot,
                    map_revision: map.revision(),
                    last_failed_replan: None,
                    confine: None,
                });
            }
        }
        _ => unreachable!("return planning only produces ToSource/ToDropoff"),
    }
    reserve_slot(used, start);
    if !route.is_empty() {
        reserve_slot(used, slot);
    }
    true
}

/// Seeds reference-counted reservations from every live unit's current cell
/// and MoveOrder goal, except the given worker's.
fn seed_used_excluding(world: &World, map: &GridMap, worker: Entity) -> HashMap<GridPos, usize> {
    let mut used = HashMap::new();
    let entities: Vec<Entity> = world
        .get_resource::<UnitIndex>()
        .map(|index| index.iter().map(|(_, entity)| *entity).collect())
        .unwrap_or_default();
    for entity in entities {
        if entity == worker {
            continue;
        }
        if let Some(position) = world.get::<SimPosition>(entity) {
            reserve_slot(&mut used, map.world_to_cell(position.current));
        }
        if let Some(order) = world.get::<MoveOrder>(entity) {
            reserve_slot(&mut used, order.goal);
        }
    }
    used
}

/// Removes a fully depleted source: index entry, entity, and its blocked 1×1
/// footprint cells through `GridMap::set_blocked`.
fn deplete_source(world: &mut World, map: &mut GridMap, source_entity: Entity) {
    let Some(footprint) = world.get::<Footprint>(source_entity).copied() else {
        return;
    };
    let Some(source) = world.get::<ResourceSource>(source_entity) else {
        return;
    };
    let (id, kind) = (source.id, source.kind);
    for cell in footprint.cells() {
        map.set_blocked(cell, false);
    }
    if let Some(mut index) = world.get_resource_mut::<ResourceIndex>() {
        index.remove_depleted(id, kind);
    }
    world.despawn(source_entity);
}

/// Atomically moves the worker's whole carry into its team stockpile and
/// empties the carry.
fn deposit_carry(world: &mut World, worker: Entity) {
    let Some(carry) = world.get::<Carry>(worker) else {
        return;
    };
    let Carry::Holding { kind, amount } = *carry else {
        return;
    };
    let amount = amount.get();
    let Some(team) = world.get::<Unit>(worker).map(|unit| unit.team) else {
        return;
    };
    if let Some(mut economy) = world.get_resource_mut::<TeamEconomy>()
        && let Some(state) = economy.0.get_mut(&team)
    {
        state.stockpile.add(kind, amount);
    }
    world.entity_mut(worker).insert(Carry::Empty);
}

#[cfg(test)]
mod tests;
