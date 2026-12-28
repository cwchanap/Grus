//! Building entities, authoritative placement validation, and construction
//! stepping. Up to `MAX_BUILDERS_PER_SITE` assigned workers advance a site at
//! once. Assignments are derived from live worker tasks; a rejected command
//! preserves the current task and progress.

use std::collections::{HashMap, HashSet};

use bevy::prelude::{Component, Entity, Resource, World};

use crate::catalog::{
    BuildingKind, Cost, MAX_BUILDERS_PER_SITE, REPAIR_HP_PER_BUILDER_SECOND, UnitKind,
    building_spec, health_at_step, is_dropoff, repair_hp_per_scrap, repairable,
};
use crate::combat::{AttackCooldown, CombatOrder, Health, LostGates, with_destination};
use crate::commands::{
    CommandResult, RejectReason, UnitIndex, approach_slots, owned_unit_entity, release_slot,
    reserve_slot,
};
use crate::economy::{
    Dropoff, ResourceIndex, TeamEconomy, WorkerTask, cancel_unit_activity, is_idle_worker,
    pick_reachable_slot_memoized_within, resume_source, return_worker_to_source,
    seed_assignment_reservations, try_spend,
};
use crate::fixture::{starting_city_area, starting_wall_interior};
use crate::ids::{BuildingId, IdAllocator, ResourceId, TeamId, UnitId};
use crate::map::{Footprint, GridMap, GridPos, ReachabilityCache};
use crate::movement::{MoveOrder, SimPosition, Unit};
use crate::production::{ProductionQueue, is_producer};
use crate::reinforcement::reinforcement_step;
use crate::research::building_unlocked;
use crate::session::gameplay_active;
use crate::visibility::{explored_by, visible_to};

#[derive(Component, Debug)]
pub struct Building {
    pub id: BuildingId,
    pub team: TeamId,
    pub kind: BuildingKind,
    pub construction: ConstructionState,
}

#[derive(Clone, Copy, Debug)]
pub struct ConstructionState {
    pub progress_seconds: f32,
    pub complete: bool,
}

/// Fractional repair healing accumulated by a damaged Wall or Gate; whole
/// `repair_hp_per_scrap(kind)` chunks spend 1 Scrap each. Removed when the
/// repair ends so no leftover progress can bank free HP.
#[derive(Component, Clone, Copy, Debug, Default, PartialEq)]
pub struct RepairProgress(pub f32);

/// Marks an incomplete Gate site placed automatically by the rebuild sweep so
/// its builders stay confined to the city interior, its unstaffed site calls
/// gatherers as well as idle workers, and destroying it half built records its
/// cell again for another rebuild.
#[derive(Component, Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct RebuiltGate;

/// Stable lookup from `BuildingId` to its entity, mirroring `UnitIndex`.
#[derive(Debug, Default, Resource)]
pub struct BuildingIndex(HashMap<BuildingId, Entity>);

impl BuildingIndex {
    pub fn entity(&self, id: BuildingId) -> Option<Entity> {
        self.0.get(&id).copied()
    }

    pub fn iter(&self) -> impl Iterator<Item = (&BuildingId, &Entity)> {
        self.0.iter()
    }

    /// Registers a spawned building entity under its id — the write half of
    /// the stable lookup, public so fixtures outside the crate can seed
    /// buildings without the placement command path.
    pub fn insert(&mut self, id: BuildingId, entity: Entity) {
        self.0.insert(id, entity);
    }

    pub(crate) fn remove(&mut self, id: BuildingId) {
        self.0.remove(&id);
    }
}

/// Transient per-batch count of construction assignments, derived from live
/// workers' tasks — a building stores no builder list. Counts are keyed by
/// owner team and site, so a stray task on a foreign unit (or a task-only
/// entity with no `Unit`) can never advance a site or consume its capacity.
/// `assigned` includes workers still walking to the site (they reserve
/// capacity); `working` counts only arrived `Constructing` workers, which are
/// the ones that advance progress.
#[derive(Debug, Default)]
pub(crate) struct BuilderCensus {
    assigned: HashMap<(TeamId, BuildingId), usize>,
    working: HashMap<(TeamId, BuildingId), usize>,
    /// Negative reachability memo for the same batch. A batch creates exactly
    /// one census, so every candidate it assigns shares the component a
    /// failed route search already proved; it dies with the census.
    reachability: ReachabilityCache,
    /// The confined repair search's own memo, never mixed with the
    /// unconfined component cache above.
    repair_reachability: ReachabilityCache,
}

impl BuilderCensus {
    pub(crate) fn new(world: &mut World) -> Self {
        let mut census = Self::default();
        {
            let mut query = world.query::<(&WorkerTask, &Unit)>();
            for (task, unit) in query.iter(world) {
                census.record(task, unit.team);
            }
        }
        census
    }

    fn record(&mut self, task: &WorkerTask, team: TeamId) {
        match task {
            WorkerTask::ToConstruction { building, .. } => {
                *self.assigned.entry((team, *building)).or_default() += 1;
            }
            WorkerTask::Constructing { building, .. } => {
                *self.assigned.entry((team, *building)).or_default() += 1;
                *self.working.entry((team, *building)).or_default() += 1;
            }
            WorkerTask::Idle
            | WorkerTask::ToSource { .. }
            | WorkerTask::Gathering { .. }
            | WorkerTask::ToDropoff { .. } => {}
        }
    }

    pub(crate) fn forget(&mut self, task: &WorkerTask, team: TeamId) {
        let (building, working) = match task {
            WorkerTask::ToConstruction { building, .. } => (building, false),
            WorkerTask::Constructing { building, .. } => (building, true),
            WorkerTask::Idle
            | WorkerTask::ToSource { .. }
            | WorkerTask::Gathering { .. }
            | WorkerTask::ToDropoff { .. } => return,
        };
        let key = (team, *building);
        if let Some(count) = self.assigned.get_mut(&key) {
            *count = count.saturating_sub(1);
        }
        if working && let Some(count) = self.working.get_mut(&key) {
            *count = count.saturating_sub(1);
        }
    }

    pub(crate) fn assigned(&self, team: TeamId, building: BuildingId) -> usize {
        self.assigned.get(&(team, building)).copied().unwrap_or(0)
    }

    pub(crate) fn working(&self, team: TeamId, building: BuildingId) -> usize {
        self.working.get(&(team, building)).copied().unwrap_or(0)
    }

    pub(crate) fn has_room(&self, team: TeamId, building: BuildingId) -> bool {
        self.assigned(team, building) < MAX_BUILDERS_PER_SITE
    }
}

/// Live builder census for one team's site: `(assigned, working)`, where
/// assigned includes workers still walking to the site and working counts
/// only arrived `Constructing` workers. Read by the bridge's HUD snapshot;
/// no building stores a builder list.
pub fn builder_counts(world: &mut World, team: TeamId, building: BuildingId) -> (usize, usize) {
    let census = BuilderCensus::new(world);
    (
        census.assigned(team, building),
        census.working(team, building),
    )
}

/// A site already resolved against one team and confirmed owned, with its
/// footprint read once. `confined` marks a completed, repairable, damaged
/// building or an automatic rebuilt Gate site staffed through the confined
/// city-interior path. Batch commands resolve their target into this value
/// once per command and reuse it for every candidate; `assign_builder` builds
/// one for callers that still start from an unchecked id so a stale id can
/// never be staffed across teams.
#[derive(Clone, Copy)]
pub(crate) struct ValidatedSite {
    id: BuildingId,
    footprint: Footprint,
    confined: bool,
}

fn validated_site_from_entity(
    world: &World,
    team: TeamId,
    site: BuildingId,
    entity: Entity,
) -> Result<ValidatedSite, RejectReason> {
    let building = world
        .get::<Building>(entity)
        .ok_or(RejectReason::BuildingMissing)?;
    if building.team != team {
        return Err(RejectReason::NotOwned);
    }
    if building.construction.complete {
        return Err(RejectReason::Locked);
    }
    let footprint = *world
        .get::<Footprint>(entity)
        .ok_or(RejectReason::BuildingMissing)?;
    Ok(ValidatedSite {
        id: site,
        footprint,
        confined: false,
    })
}

/// The automatic staffing resolver: incomplete owned construction sites plus
/// completed, repairable, damaged Team-1 Walls and Gates (repair sites).
/// Rebuilt Gate sites and repair sites confine automatic builders to the city
/// interior.
fn staffable_site(
    world: &World,
    team: TeamId,
    site: BuildingId,
) -> Result<ValidatedSite, RejectReason> {
    let entity = world
        .get_resource::<BuildingIndex>()
        .and_then(|index| index.entity(site))
        .ok_or(RejectReason::BuildingMissing)?;
    let building = world
        .get::<Building>(entity)
        .ok_or(RejectReason::BuildingMissing)?;
    if building.team != team {
        return Err(RejectReason::NotOwned);
    }
    let repair = building.construction.complete;
    if repair
        && !(building.team == TeamId(1)
            && repairable(building.kind)
            && world
                .get::<Health>(entity)
                .is_some_and(|health| health.current < health.max))
    {
        return Err(RejectReason::Locked);
    }
    let footprint = *world
        .get::<Footprint>(entity)
        .ok_or(RejectReason::BuildingMissing)?;
    let confined = repair || world.get::<RebuiltGate>(entity).is_some();
    Ok(ValidatedSite {
        id: site,
        footprint,
        confined,
    })
}

/// Assigns one worker to a staffable owned site (an incomplete construction
/// site or a damaged completed repair site): capacity, a free
/// immediate-perimeter slot, then a route. Only a fully validated assignment
/// cancels the old task; a rejection leaves the old task, its reservation, the
/// site's progress and `Carry` untouched. The worker must not already be
/// assigned to `site`. `resume` is the gathering source to remember.
///
/// `used` must be seeded from every issuer-visible claim **including this
/// candidate's own** current cell and `MoveOrder` goal; this helper releases
/// those exactly once, so a second worker's claim on the same cell keeps it
/// reserved. The unchecked id is resolved here once so a stale site can never
/// be staffed across teams; batch callers that already resolved the target
/// use the prevalidated helper instead of repeating this lookup.
pub(crate) fn assign_builder(
    world: &mut World,
    map: &GridMap,
    worker: Entity,
    site: BuildingId,
    resume: Option<ResourceId>,
    used: &mut HashMap<GridPos, usize>,
    census: &mut BuilderCensus,
) -> Result<(), RejectReason> {
    if world.get::<SimPosition>(worker).is_none() {
        return Err(RejectReason::UnknownUnit);
    }
    let team = world
        .get::<Unit>(worker)
        .map(|unit| unit.team)
        .ok_or(RejectReason::UnknownUnit)?;
    let site = staffable_site(world, team, site)?;
    assign_builder_at_site(world, map, worker, site, resume, used, census)
}

/// The shared assignment body for an already validated site: capacity, a free
/// immediate-perimeter slot, then a route, followed by the atomic task/order
/// swap and reservation/census updates. Never re-reads or rechecks the site.
/// Repair and automatic rebuilt-Gate sites confine the worker, slots, route
/// and their own reachability memo to the city interior.
fn assign_builder_at_site(
    world: &mut World,
    map: &GridMap,
    worker: Entity,
    site: ValidatedSite,
    resume: Option<ResourceId>,
    used: &mut HashMap<GridPos, usize>,
    census: &mut BuilderCensus,
) -> Result<(), RejectReason> {
    let Some(position) = world.get::<SimPosition>(worker).copied() else {
        return Err(RejectReason::UnknownUnit);
    };
    let Some(team) = world.get::<Unit>(worker).map(|unit| unit.team) else {
        return Err(RejectReason::UnknownUnit);
    };
    let start = map.world_to_cell(position.current);
    let confine = site.confined.then(starting_wall_interior);
    if let Some(area) = confine
        && !area.contains(start)
    {
        return Err(RejectReason::Unreachable);
    }
    let old_task = world.get::<WorkerTask>(worker).cloned();
    let old_goal = world.get::<MoveOrder>(worker).map(|order| order.goal);
    release_slot(used, start);
    if let Some(goal) = old_goal {
        release_slot(used, goal);
    }

    let assignment = (|| {
        if !census.has_room(team, site.id) {
            return Err(RejectReason::Crowded);
        }
        let keys: HashSet<GridPos> = used.keys().copied().collect();
        let mut candidates = approach_slots(
            map,
            site.footprint,
            &keys,
            site.footprint.perimeter_cells().len(),
        );
        if let Some(area) = confine {
            candidates.retain(|cell| area.contains(*cell));
        }
        if candidates.is_empty() {
            return Err(RejectReason::Crowded);
        }
        let memo = if confine.is_some() {
            &mut census.repair_reachability
        } else {
            &mut census.reachability
        };
        pick_reachable_slot_memoized_within(map, team, start, &candidates, confine, memo)
    })();

    match assignment {
        Ok((slot, route)) => {
            let routed = !route.is_empty();
            cancel_unit_activity(world, worker);
            let task = WorkerTask::ToConstruction {
                building: site.id,
                slot,
                resume,
            };
            world.entity_mut(worker).insert(task.clone());
            if routed {
                world.entity_mut(worker).insert(MoveOrder {
                    waypoints: route,
                    next: 0,
                    goal: slot,
                    map_revision: map.revision(),
                    last_failed_replan: None,
                    confine,
                });
            }
            if let Some(old) = old_task {
                census.forget(&old, team);
            }
            census.record(&task, team);
            reserve_slot(used, start);
            if routed {
                reserve_slot(used, slot);
            }
            Ok(())
        }
        Err(reason) => {
            reserve_slot(used, start);
            if let Some(goal) = old_goal {
                reserve_slot(used, goal);
            }
            Err(reason)
        }
    }
}

/// Releases one already-unassigned worker: hand it to the nearest reachable
/// same-team understaffed site (squared footprint distance, then `BuildingId`),
/// otherwise return it to its remembered gathering source, otherwise leave it
/// `Idle`. `Carry` is never touched and failed automatic routing is silent.
/// `skip` names a site the worker's route just failed toward: retrying it
/// here cannot succeed, so the bounded idle sweep may retry it later.
pub(crate) fn release_builder(
    world: &mut World,
    map: &GridMap,
    worker: Entity,
    resume: Option<ResourceId>,
    skip: Option<BuildingId>,
    used: &mut HashMap<GridPos, usize>,
    census: &mut BuilderCensus,
) {
    for site in understaffed_sites(world, worker, census) {
        if Some(site) == skip {
            continue;
        }
        if assign_builder(world, map, worker, site, resume, used, census).is_ok() {
            return;
        }
    }
    if let Some(source) = resume {
        return_worker_to_source(world, map, worker, source, used);
    }
}

/// Incomplete same-team sites with spare builder capacity, nearest first by
/// squared distance from the worker's current position to the footprint, with
/// `BuildingId` breaking ties.
fn understaffed_sites(world: &World, worker: Entity, census: &BuilderCensus) -> Vec<BuildingId> {
    let Some(position) = world.get::<SimPosition>(worker).map(|state| state.current) else {
        return Vec::new();
    };
    let Some(team) = world.get::<Unit>(worker).map(|unit| unit.team) else {
        return Vec::new();
    };
    let Some(index) = world.get_resource::<BuildingIndex>() else {
        return Vec::new();
    };
    let mut sites: Vec<(f32, BuildingId)> = index
        .iter()
        .filter_map(|(id, entity)| {
            let building = world.get::<Building>(*entity)?;
            let footprint = world.get::<Footprint>(*entity)?;
            (!building.construction.complete && building.team == team && census.has_room(team, *id))
                .then_some((
                    footprint.closest_point(position).distance_squared(position),
                    *id,
                ))
        })
        .collect();
    sites.sort_by(|(distance_a, id_a), (distance_b, id_b)| {
        distance_a
            .total_cmp(distance_b)
            .then_with(|| id_a.cmp(id_b))
    });
    sites.into_iter().map(|(_, id)| id).collect()
}

/// Releases construction workers captured from a destroyed site, after the
/// site's `BuildingIndex` entry and entity are already gone. Every affected
/// assignment is cleared first, so the destroyed site can never be chosen as a
/// replacement target and no completion effect is granted.
pub(crate) fn release_destroyed_builders(
    world: &mut World,
    map: &GridMap,
    affected: Vec<(UnitId, Entity, TeamId, Option<ResourceId>)>,
) {
    for (_, entity, _, _) in &affected {
        cancel_unit_activity(world, *entity);
    }
    let releases = affected
        .into_iter()
        .map(|(id, entity, team, resume)| (id, entity, team, resume, None));
    release_construction_batch(world, map, releases.collect());
}

/// Releases `ToConstruction` workers whose movement route failed, after every
/// movement snapshot writeback finished. Once accepted, construction staffing
/// is system-owned, so the failure cancels silently without `LastRouteReject`
/// feedback; the just-failed site is skipped and the idle sweep retries it on
/// a later whole second.
pub(crate) fn release_failed_construction_routes(
    world: &mut World,
    map: &GridMap,
    mut workers: Vec<Entity>,
) {
    workers.sort_by_key(|entity| world.get::<Unit>(*entity).map(|unit| unit.id));
    workers.dedup();
    let mut affected = Vec::new();
    for worker in workers {
        let Some(task) = world.get::<WorkerTask>(worker).cloned() else {
            continue;
        };
        let WorkerTask::ToConstruction {
            building, resume, ..
        } = task
        else {
            continue;
        };
        let Some(unit) = world.get::<Unit>(worker).copied() else {
            continue;
        };
        cancel_unit_activity(world, worker);
        affected.push((unit.id, worker, unit.team, resume, Some(building)));
    }
    release_construction_batch(world, map, affected);
}

/// One pending construction release: stable id, entity, owner, the remembered
/// gathering source, and an optional just-failed site to skip.
type ConstructionRelease = (
    UnitId,
    Entity,
    TeamId,
    Option<ResourceId>,
    Option<BuildingId>,
);

/// The shared release loop: stable `UnitId` order, one transient census, and
/// one fog-aware reservation map per team seeded lazily after every affected
/// assignment was cleared, so a later worker in the same batch sees each
/// earlier assignment and can never double-book its slot. `skip` names a site
/// the worker's route just failed toward (that retry cannot succeed).
fn release_construction_batch(
    world: &mut World,
    map: &GridMap,
    mut releases: Vec<ConstructionRelease>,
) {
    releases.sort_by_key(|(id, ..)| *id);
    let mut census = BuilderCensus::new(world);
    let mut used_by_team: HashMap<TeamId, HashMap<GridPos, usize>> = HashMap::new();
    for (_, entity, team, resume, skip) in releases {
        let used = used_by_team
            .entry(team)
            .or_insert_with(|| seed_assignment_reservations(world, map, team, &[]));
        release_builder(world, map, entity, resume, skip, used, &mut census);
    }
}

/// Authoritative placement validation. Checks, in order: kind
/// unlocked/buildable → footprint in bounds → every footprint cell explored →
/// footprint cells walkable and free of any unit's current cell or claimed
/// `MoveOrder` goal the issuer can see, with fully hidden enemy *buildings*
/// treated as free ground → affordability → at least one potential
/// immediate-perimeter approach cell. The explored check runs before the
/// occupancy scan, and the scan itself only counts occupancy the issuer can
/// observe — hidden enemy units, their move goals, and hidden enemy building
/// footprints never produce `Occupied`, so the preview cannot map them.
/// Terrain, resources and own buildings stay honest regardless of vision:
/// static or own-map state, and those cells can never accept a building
/// anyway. A hidden unit standing inside an accepted footprint is displaced
/// at apply time; a hidden enemy building overlaps nothing because the apply
/// path re-checks real occupancy. Mutates nothing; apply the returned
/// footprint only after every check passes.
///
/// Placement is worker-independent: no owner is chosen or routed here, so a
/// disconnected or fully reserved perimeter still passes. The final floor is
/// only a no-refund safeguard against a footprint no approach cell could
/// ever serve: at least one immediate-perimeter cell must be in bounds and
/// unexplored, known walkable, or hidden behind an unobserved enemy building
/// (unknown and hidden cells stay potential so the preview never maps them).
/// No map clone, no A*, and no connectivity test.
pub fn validate_placement(
    world: &World,
    map: &GridMap,
    issuer: TeamId,
    kind: BuildingKind,
    anchor: GridPos,
) -> Result<Footprint, RejectReason> {
    // 1. kind buildable. Research Centers are seeded, never placed. Kinds
    // the catalogue marks `team1_only` reject a foreign issuer — the flag
    // is authored per-kind so a new tower can never be placeable by Team 2
    // while the Team-1-only combat pass would leave it unfireable.
    // Research-gated kinds (FlameTower 25%, CrystalLance 50%) additionally
    // need the live point total at their catalogue threshold — preview and
    // applied placement share this one authoritative rule, before any
    // currency is spent or state allocated.
    let spec = building_spec(kind);
    if kind == BuildingKind::ResearchCenter
        || (issuer != TeamId(1) && spec.team1_only)
        || !building_unlocked(world, kind)
    {
        return Err(RejectReason::Locked);
    }

    let footprint = Footprint::new(anchor, spec.width, spec.height);

    // 2. footprint in bounds.
    if !footprint.cells().iter().all(|cell| map.in_bounds(*cell)) {
        return Err(RejectReason::OutOfBounds);
    }

    // 3. every footprint cell explored — immediately after bounds and before
    // the all-unit occupancy set below, so an `Occupied` reject can never
    // leak a hidden enemy unit, building, or claimed move goal.
    if !footprint
        .cells()
        .iter()
        .all(|cell| explored_by(world, issuer, *cell))
    {
        return Err(RejectReason::Unexplored);
    }

    // 4. footprint cells walkable and free of any observable unit's current
    // cell or reserved MoveOrder goal: placement would block the cells and
    // permanently entomb a unit standing inside the footprint (find_path
    // needs a walkable start), or strand a unit whose goal lies inside on a
    // preserved order that can never replan onto blocked cells. Positions
    // reserve only when the issuer can observe them — a hidden enemy's cell
    // must never surface as an `Occupied` reject through the preview; apply
    // handles that collision by displacement instead. Goals reserve only
    // for the owner: a MoveOrder is private intent no foreign team can
    // observe, so an enemy goal never reserves — not even on currently
    // visible ground, where admitting it would map the unseen unit's
    // destination. Own units are always observable to their issuer, and
    // every own goal reserves — there is no prechosen exempt worker.
    let unit_cells = seed_assignment_reservations(world, map, issuer, &[]);
    // Cells blocked by a *hidden* enemy building are treated as free: a
    // building is dynamic state the issuer cannot remember (no last-seen
    // ghosts), so an `Occupied` from its footprint would map it exactly —
    // the preview must answer explored-hidden ground like identical empty
    // ground. The hidden/honest classification is per footprint — the same
    // any-cell `visible_to` rule presentation, combat and targeting use —
    // so a partially visible building exposes its whole footprint and only
    // a fully hidden one contributes free cells. Terrain, resources and
    // own buildings are static or own state and stay honest. The apply
    // path re-checks real occupancy, because two real buildings can never
    // overlap.
    let mut hidden_enemy_cells: HashSet<GridPos> = HashSet::new();
    if let Some(index) = world.get_resource::<BuildingIndex>() {
        for (_, building_entity) in index.iter() {
            let owner = world
                .get::<Building>(*building_entity)
                .map(|building| building.team);
            if owner == Some(issuer) {
                continue;
            }
            if let Some(building_footprint) = world.get::<Footprint>(*building_entity)
                && !visible_to(world, issuer, *building_footprint)
            {
                hidden_enemy_cells.extend(building_footprint.cells());
            }
        }
    }
    if !footprint.cells().iter().all(|cell| {
        (map.is_walkable(*cell) || hidden_enemy_cells.contains(cell))
            && !unit_cells.contains_key(cell)
    }) {
        return Err(RejectReason::Occupied);
    }

    // 5. affordable — the immutable all-four-field check; the preview
    // never spends.
    let affordable = world
        .get_resource::<TeamEconomy>()
        .and_then(|economy| economy.0.get(&issuer))
        .is_some_and(|state| state.stockpile.can_afford(spec.cost));
    if !affordable {
        return Err(RejectReason::InsufficientResources);
    }

    // 6. at least one potential immediate-perimeter approach cell. Only
    // static knowledge decides this floor — never a worker, a unit's
    // temporary claim or route connectivity. Unexplored ground and a hidden
    // enemy building's perimeter cells stay potential so the preview cannot
    // map them, and a hidden blocker never invalidates an otherwise usable
    // site: the automatic staffing step can wait for a later opening.
    if !footprint.perimeter_cells().iter().any(|cell| {
        map.in_bounds(*cell)
            && (!explored_by(world, issuer, *cell)
                || map.is_walkable(*cell)
                || hidden_enemy_cells.contains(cell))
    }) {
        return Err(RejectReason::Unreachable);
    }

    Ok(footprint)
}

/// Claims a footprint's cells on the map: Gate cells become the
/// human-passable flag `is_traversable_for` honours for `TeamId(1)`, every
/// other building blocks its cells outright. A claimed cell is cleared from
/// `LostGates`, so building on a destroyed Gate's cell removes its mark.
fn claim_footprint_cells(
    world: &mut World,
    map: &mut GridMap,
    kind: BuildingKind,
    footprint: Footprint,
) {
    let claimed: HashSet<GridPos> = footprint.cells().into_iter().collect();
    for cell in &claimed {
        if kind == BuildingKind::Gate {
            map.set_gate(*cell);
        } else {
            map.set_blocked(*cell, true);
        }
    }
    if let Some(mut lost) = world.get_resource_mut::<LostGates>() {
        lost.0.retain(|cell| !claimed.contains(cell));
    }
}

/// Spawns the `Building`/`Footprint`/`Health` bundle at full health and
/// registers it in `BuildingIndex`. `construction` carries the caller's
/// state — a fresh site for placed buildings, `complete` for authored
/// fixtures.
fn spawn_building(
    world: &mut World,
    id: BuildingId,
    team: TeamId,
    kind: BuildingKind,
    footprint: Footprint,
    construction: ConstructionState,
) -> Entity {
    let spec = building_spec(kind);
    // Reinforcement is live at creation: a Team 1 Wall or Gate placed or
    // rebuilt at a bought step starts at that step's health. Fixture seeding
    // runs before any purchase (the resource is absent → step 0), so it
    // still seeds step-0 health.
    let max = if team == TeamId(1) {
        health_at_step(kind, reinforcement_step(world))
    } else {
        spec.max_health
    };
    let entity = world
        .spawn((
            Building {
                id,
                team,
                kind,
                construction,
            },
            footprint,
            Health { current: max, max },
        ))
        .id();
    world
        .get_resource_or_insert_with(BuildingIndex::default)
        .insert(id, entity);
    entity
}

/// Applies an accepted `PlaceBuilding`: validates first, re-checks real
/// occupancy and preflights a landing cell for every hidden occupant, then
/// spends the cost atomically — all before any map, task or entity change —
/// and finally allocates the `BuildingId`, displaces hidden occupants and
/// retargets stranded goals, claims the footprint, spawns the incomplete site
/// at zero progress and staffs it automatically against the committed map.
/// `footprint_landings` refuses a placement whose occupants have nowhere to
/// land before the charge, so acceptance can never entomb a unit.
pub(crate) fn apply_place_building(
    world: &mut World,
    map: &mut GridMap,
    issuer: TeamId,
    kind: BuildingKind,
    anchor: GridPos,
) -> CommandResult {
    place_building_site(world, map, issuer, kind, anchor, false)
}

/// Shared placement body for player commands and automatic Gate rebuilds.
/// When `rebuilt_gate` is true, [`RebuiltGate`] is inserted on the spawned
/// entity before `reassign_construction_legs` and `staff_new_site` run so
/// every automatic assignment confines builders to the city interior.
fn place_building_site(
    world: &mut World,
    map: &mut GridMap,
    issuer: TeamId,
    kind: BuildingKind,
    anchor: GridPos,
    rebuilt_gate: bool,
) -> CommandResult {
    let mut result = CommandResult::default();
    let footprint = match validate_placement(world, map, issuer, kind, anchor) {
        Ok(footprint) => footprint,
        Err(reason) => {
            result.reject = Some(reason);
            return result;
        }
    };

    // The knowledge-aware validator deliberately passes footprints over
    // hidden enemy building cells (fog privacy), but two real buildings can
    // never overlap: the committed command re-checks real occupancy and
    // rejects instead. A one-shot command rejection is the accepted
    // shared-map channel — unlike the mouse-motion preview, an actual
    // command never maps hidden state on its own.
    if footprint.cells().iter().any(|cell| !map.is_walkable(*cell)) {
        result.reject = Some(RejectReason::Occupied);
        return result;
    }

    // A hidden occupant inside the footprint must have a landing cell outside
    // it. This whole-map search runs before the spend: if even one has none,
    // reject here rather than claim the cells and entomb a unit on an
    // unwalkable start the route planner can never leave.
    let Some(landings) = footprint_landings(world, map, footprint) else {
        result.reject = Some(RejectReason::Occupied);
        return result;
    };

    // Spend before any side effect: a failed `try_spend` here (validation
    // passed but the stockpile moved between preview and apply, or a caller
    // drove apply on a changed world) must leave the map, every task and
    // every currency field untouched.
    let spec = building_spec(kind);
    if !try_spend(world, issuer, spec.cost) {
        result.reject = Some(RejectReason::InsufficientResources);
        return result;
    }

    let id = world.resource_mut::<IdAllocator>().allocate_building();

    // A hidden enemy unit can stand inside an accepted footprint — its cell
    // was excluded from occupancy — so push the preflighted occupants out
    // before the cells block; otherwise it would be entombed on an
    // unwalkable start cell that `find_path` can never route from. A hidden
    // move goal inside the footprint is likewise retargeted to open ground so
    // the preserved order can never strand on blocked cells. Construction
    // legs are only cleared here; they are reassigned after the claim so
    // their slots and routes see the committed footprint instead of walking
    // into it.
    let mut construction_legs = displace_footprint_occupants(world, map, &landings);
    construction_legs.extend(retarget_footprint_goals(world, map, footprint));

    claim_footprint_cells(world, map, kind, footprint);
    // Sites use full owning-building health from placement; construction
    // progress does not scale it.
    let entity = spawn_building(
        world,
        id,
        issuer,
        kind,
        footprint,
        ConstructionState {
            progress_seconds: 0.0,
            complete: false,
        },
    );
    if rebuilt_gate {
        world.entity_mut(entity).insert(RebuiltGate);
    }

    // Only now, with the footprint blocked, choose fresh slots/routes for
    // the construction legs the placement invalidated, then staff the new
    // site from the remaining eligible workers on the same committed map.
    reassign_construction_legs(world, map, construction_legs);
    staff_new_site(world, map, issuer, id, footprint);

    result
}

/// Staffs a freshly placed site automatically. Candidates are the owner's
/// workers in rank order: `Idle` with no active move or combat order first,
/// then gatherers (`ToSource`/`Gathering`/`ToDropoff`); each group is ordered
/// by squared distance to the footprint and stable `UnitId`. Only a fully
/// validated assignment touches a candidate, unreachable candidates are
/// skipped and running out of candidates is a legal understaffed site.
fn staff_new_site(
    world: &mut World,
    map: &GridMap,
    issuer: TeamId,
    site: BuildingId,
    footprint: Footprint,
) {
    let candidates = auto_staff_candidates(world, issuer, footprint, false);
    if candidates.is_empty() {
        return;
    }
    let mut used = seed_assignment_reservations(world, map, issuer, &[]);
    let mut census = BuilderCensus::new(world);
    for entity in candidates {
        if !census.has_room(issuer, site) {
            break;
        }
        let resume = resume_source(world, entity);
        let _ = assign_builder(world, map, entity, site, resume, &mut used, &mut census);
    }
}

/// The automatic-staffing candidate order, excluding every worker already
/// building, carrying an explicit order, or of another team/kind. Idle workers
/// with no active move or combat order rank first, then gatherers
/// (`ToSource`/`Gathering`/`ToDropoff`); each group is ordered by squared
/// distance to the footprint and stable `UnitId`. `idle_only` keeps the
/// gatherers out for the idle-only construction and repair sweeps, so neither
/// can steal a gathering worker. Returned as entities; the caller assigns
/// them one by one.
fn auto_staff_candidates(
    world: &World,
    issuer: TeamId,
    footprint: Footprint,
    idle_only: bool,
) -> Vec<Entity> {
    let Some(index) = world.get_resource::<UnitIndex>() else {
        return Vec::new();
    };
    let mut candidates: Vec<(u8, f32, UnitId, Entity)> = Vec::new();
    for (_, entity) in index.iter() {
        let Some(unit) = world.get::<Unit>(*entity) else {
            continue;
        };
        if unit.team != issuer || unit.kind != UnitKind::Worker {
            continue;
        }
        let group = match world.get::<WorkerTask>(*entity) {
            Some(WorkerTask::Idle) => {
                // `is_idle_worker` is the one idle predicate (Worker + Idle +
                // no `MoveOrder`); an explicit combat order also excludes.
                if !is_idle_worker(world, *entity) || world.get::<CombatOrder>(*entity).is_some() {
                    continue;
                }
                0
            }
            Some(
                WorkerTask::ToSource { .. }
                | WorkerTask::Gathering { .. }
                | WorkerTask::ToDropoff { .. },
            ) if !idle_only => 1,
            _ => continue,
        };
        let Some(position) = world.get::<SimPosition>(*entity) else {
            continue;
        };
        let distance = footprint
            .closest_point(position.current)
            .distance_squared(position.current);
        candidates.push((group, distance, unit.id, *entity));
    }
    candidates.sort_by(
        |(group_a, distance_a, id_a, _), (group_b, distance_b, id_b, _)| {
            group_a
                .cmp(group_b)
                .then_with(|| distance_a.total_cmp(distance_b))
                .then_with(|| id_a.cmp(id_b))
        },
    );
    candidates
        .into_iter()
        .map(|(_, _, _, entity)| entity)
        .collect()
}

/// Applies an accepted `ResumeConstruction` on an incomplete owned building to
/// the whole issuer batch. The target is validated once; every worker is then
/// validated independently and reported per unit. Candidates are sorted and
/// deduplicated, and an already-assigned worker is an accepted no-op. Any
/// other worker transfers only after capacity, a free approach slot and a
/// route validate, so an accepted batch never evicts a current builder.
/// Accumulated progress, every rejected worker's task/order/reservation/Carry
/// and the site's builder set are untouched by a rejection.
pub(crate) fn apply_resume_construction(
    world: &mut World,
    map: &GridMap,
    issuer: TeamId,
    mut workers: Vec<UnitId>,
    building: BuildingId,
) -> CommandResult {
    let mut result = CommandResult::default();
    let site = match validate_resume_target(world, issuer, building) {
        Ok(site) => site,
        Err(reason) => {
            result.reject = Some(reason);
            return result;
        }
    };
    workers.sort_unstable();
    workers.dedup();

    // One fog-aware reservation map and one transient census for the whole
    // batch: each accepted transfer updates both before the next candidate.
    // The target was resolved once above, so no candidate repeats that lookup.
    let mut used = seed_assignment_reservations(world, map, issuer, &[]);
    let mut census = BuilderCensus::new(world);
    for id in workers {
        let entity = match owned_unit_entity(world, id, issuer) {
            Ok(entity) => entity,
            Err(reason) => {
                result.rejected_units.push((id, reason));
                continue;
            }
        };
        if !world
            .get::<Unit>(entity)
            .is_some_and(|unit| unit.kind == UnitKind::Worker)
        {
            result.rejected_units.push((id, RejectReason::NotWorker));
            continue;
        }
        if matches!(
            world.get::<WorkerTask>(entity),
            Some(
                WorkerTask::ToConstruction { building: assigned, .. }
                    | WorkerTask::Constructing { building: assigned, .. }
            ) if *assigned == building
        ) {
            result.accepted_units.push(id);
            continue;
        }
        let resume = resume_source(world, entity);
        match assign_builder_at_site(world, map, entity, site, resume, &mut used, &mut census) {
            Ok(()) => result.accepted_units.push(id),
            Err(reason) => result.rejected_units.push((id, reason)),
        }
    }
    result
}

/// Resolves a building id a command may act on. A hidden enemy building is
/// indistinguishable from an absent id (`BuildingMissing`), so probing ids
/// can never count or map hidden enemy construction; a *visible* enemy
/// building stays honest (`NotOwned` from the caller) because current
/// vision already reveals it. Full-information worlds (no VisibilityMap)
/// keep the plain ownership answer.
pub(crate) fn commandable_building_entity(
    world: &World,
    issuer: TeamId,
    building: BuildingId,
) -> Result<Entity, RejectReason> {
    let entity = world
        .get_resource::<BuildingIndex>()
        .and_then(|index| index.entity(building))
        .ok_or(RejectReason::BuildingMissing)?;
    let state = world
        .get::<Building>(entity)
        .ok_or(RejectReason::BuildingMissing)?;
    if state.team != issuer {
        let footprint = world
            .get::<Footprint>(entity)
            .copied()
            .ok_or(RejectReason::BuildingMissing)?;
        if !visible_to(world, issuer, footprint) {
            return Err(RejectReason::BuildingMissing);
        }
    }
    Ok(entity)
}

/// The shared owned-and-complete tail every completed-building command
/// applies after `commandable_building_entity` resolves: a foreign
/// building is `NotOwned`, an incomplete one `Locked`. Returns the entity
/// so the caller can finish its kind-specific check.
pub(crate) fn commandable_completed_building(
    world: &World,
    issuer: TeamId,
    building: BuildingId,
) -> Result<Entity, RejectReason> {
    let building_entity = commandable_building_entity(world, issuer, building)?;
    let state = world
        .get::<Building>(building_entity)
        .ok_or(RejectReason::BuildingMissing)?;
    if state.team != issuer {
        return Err(RejectReason::NotOwned);
    }
    if !state.construction.complete {
        return Err(RejectReason::Locked);
    }
    Ok(building_entity)
}

/// Resume target validation: building exists (fog-aware) → owned →
/// incomplete, returning the footprint read once for the whole batch.
fn validate_resume_target(
    world: &World,
    issuer: TeamId,
    building: BuildingId,
) -> Result<ValidatedSite, RejectReason> {
    let entity = commandable_building_entity(world, issuer, building)?;
    validated_site_from_entity(world, issuer, building, entity)
}

/// Every unit standing inside `footprint` with the nearest open cell it will
/// be pushed to, or `None` when even a whole-map search finds no landing for
/// one of them. The caller must run this before spending and reject on `None`:
/// claiming the footprint would block the occupant's only cell, leaving it on
/// an unwalkable start the route planner can never leave.
fn footprint_landings(
    world: &World,
    map: &GridMap,
    footprint: Footprint,
) -> Option<Vec<(Entity, GridPos)>> {
    let footprint_cells: HashSet<GridPos> = footprint.cells().into_iter().collect();
    let entities: Vec<Entity> = world
        .get_resource::<UnitIndex>()
        .map(|index| index.iter().map(|(_, entity)| *entity).collect())
        .unwrap_or_default();
    let mut landings = Vec::new();
    for entity in entities {
        let Some(cell) = world
            .get::<SimPosition>(entity)
            .map(|position| map.world_to_cell(position.current))
        else {
            continue;
        };
        if !footprint_cells.contains(&cell) {
            continue;
        }
        landings.push((entity, nearest_open_cell(map, cell, &footprint_cells)?));
    }
    Some(landings)
}

/// Pushes the preflighted `landings` onto their open cells outside the
/// footprint. Runs just before the footprint blocks: validation only rejects
/// occupancy the issuer can see, so a hidden enemy unit can be inside an
/// accepted footprint, and leaving it there would entomb it. Displaced
/// construction workers have their legs cleared and returned; the caller
/// reassigns them only after the claim, against the committed map.
fn displace_footprint_occupants(
    world: &mut World,
    map: &GridMap,
    landings: &[(Entity, GridPos)],
) -> Vec<(Entity, TeamId, BuildingId, Option<ResourceId>)> {
    let mut displaced: Vec<(Entity, TeamId, BuildingId, Option<ResourceId>)> = Vec::new();
    for (entity, open) in landings {
        let center = map.cell_center(*open);
        if let Some(mut position) = world.get_mut::<SimPosition>(*entity) {
            // Teleport semantics: `previous` collapses onto `current` so the
            // interpolated Godot view does not slide across the displacement.
            position.previous = center;
            position.current = center;
        }
        let task = world.get::<WorkerTask>(*entity).cloned();
        if let Some(
            WorkerTask::ToConstruction {
                building, resume, ..
            }
            | WorkerTask::Constructing { building, resume },
        ) = task
        {
            cancel_unit_activity(world, *entity);
            if let Some(team) = world.get::<Unit>(*entity).map(|unit| unit.team) {
                displaced.push((*entity, team, building, resume));
            }
        }
    }
    displaced
}

/// Retargets every `MoveOrder` whose goal lies inside `footprint` to open
/// ground outside it, moving the paired worker-task slot in lockstep.
/// Validation only rejects goals the issuer can see, so a hidden enemy
/// route can end inside an accepted footprint; leaving either the goal or
/// its task slot behind would strand the unit — arrival compares the cell
/// against the stored slot, and a slot inside the blocked footprint can
/// never match again. The next map revision replans the route to the new
/// goal.
///
/// Construction legs are never rewritten here: their slots and routes depend
/// on the post-claim map, so they are cleared and returned for the caller's
/// `reassign_construction_legs` after the footprint is committed.
fn retarget_footprint_goals(
    world: &mut World,
    map: &GridMap,
    footprint: Footprint,
) -> Vec<(Entity, TeamId, BuildingId, Option<ResourceId>)> {
    let footprint_cells: HashSet<GridPos> = footprint.cells().into_iter().collect();
    let entities: Vec<Entity> = world
        .get_resource::<UnitIndex>()
        .map(|index| index.iter().map(|(_, entity)| *entity).collect())
        .unwrap_or_default();
    let mut construction: Vec<(Entity, TeamId, BuildingId, Option<ResourceId>)> = Vec::new();
    for entity in entities {
        let Some(order) = world.get::<MoveOrder>(entity) else {
            continue;
        };
        if !footprint_cells.contains(&order.goal) {
            continue;
        }
        let task = world.get::<WorkerTask>(entity).cloned();
        if let Some(WorkerTask::ToConstruction {
            building, resume, ..
        }) = &task
        {
            let (building, resume) = (*building, *resume);
            cancel_unit_activity(world, entity);
            if let Some(team) = world.get::<Unit>(entity).map(|unit| unit.team) {
                construction.push((entity, team, building, resume));
            }
            continue;
        }
        // The replacement slot stays on the task target's immediate
        // perimeter when one is still walkable, so drop-off remains adjacent;
        // otherwise the nearest open cell (a plain Move has no task target).
        // A target with no open perimeter cell at all frees the worker
        // instead of stranding it.
        let new_goal = task
            .as_ref()
            .and_then(|task| task_target_footprint(world, task))
            .and_then(|target| first_open_perimeter_cell(map, target, &footprint_cells))
            .or_else(|| nearest_open_cell(map, order.goal, &footprint_cells));
        let Some(goal) = new_goal else {
            cancel_unit_activity(world, entity);
            continue;
        };
        if let Some(mut order) = world.get_mut::<MoveOrder>(entity) {
            order.goal = goal;
            order.last_failed_replan = None;
        }
        // An attack-move stores its destination separately from the route
        // goal; a destination left inside the footprint makes the next
        // combat tick's `resume_destination` discard this retargeted route
        // and fail re-pathing onto the now-blocked cell, stranding the unit
        // with a live order. Re-anchor it in lockstep, exactly like the
        // worker-task slot below.
        if let Some(combat) = world.get::<CombatOrder>(entity).filter(|combat| {
            matches!(
                &**combat,
                CombatOrder::AttackMove { destination, .. } if footprint_cells.contains(destination)
            )
        }) {
            let reanchored = with_destination(combat, goal);
            world.entity_mut(entity).insert(reanchored);
        }
        // Arrival compares the worker's cell against the stored task slot:
        // a slot left inside the blocked footprint could never match again,
        // so it moves in lockstep with the goal.
        let retargeted = match task {
            Some(WorkerTask::ToSource { source, slot }) if footprint_cells.contains(&slot) => {
                Some(WorkerTask::ToSource { source, slot: goal })
            }
            Some(WorkerTask::ToDropoff {
                source,
                dropoff,
                slot,
            }) if footprint_cells.contains(&slot) => Some(WorkerTask::ToDropoff {
                source,
                dropoff,
                slot: goal,
            }),
            _ => None,
        };
        if let Some(task) = retargeted {
            world.entity_mut(entity).insert(task);
        }
    }

    construction
}

/// Reassigns cleared construction legs against `map`'s committed state: one
/// fog-aware reservation map per team, stable `UnitId` order, and the release
/// fallback for a worker left without a valid slot. Must run after any
/// footprint claim so slots and routes never cross or end on the new cells.
fn reassign_construction_legs(
    world: &mut World,
    map: &GridMap,
    mut legs: Vec<(Entity, TeamId, BuildingId, Option<ResourceId>)>,
) {
    if legs.is_empty() {
        return;
    }
    legs.sort_by_key(|(entity, _, _, _)| world.get::<Unit>(*entity).map(|unit| unit.id));
    let mut census = BuilderCensus::new(world);
    let mut used_by_team: HashMap<TeamId, HashMap<GridPos, usize>> = HashMap::new();
    for (entity, team, building, resume) in legs {
        let used = used_by_team
            .entry(team)
            .or_insert_with(|| seed_assignment_reservations(world, map, team, &[]));
        if assign_builder(world, map, entity, building, resume, used, &mut census).is_err() {
            release_builder(
                world,
                map,
                entity,
                resume,
                Some(building),
                used,
                &mut census,
            );
        }
    }
}

/// The footprint a walking worker task is heading for: its construction
/// site, resource source, or drop-off building.
fn task_target_footprint(world: &World, task: &WorkerTask) -> Option<Footprint> {
    let entity = match task {
        WorkerTask::ToConstruction { building, .. } => world
            .get_resource::<BuildingIndex>()
            .and_then(|index| index.entity(*building)),
        WorkerTask::ToDropoff { dropoff, .. } => world
            .get_resource::<BuildingIndex>()
            .and_then(|index| index.entity(*dropoff)),
        WorkerTask::ToSource { source, .. } => world
            .get_resource::<ResourceIndex>()
            .and_then(|index| index.entity(*source)),
        _ => return None,
    }?;
    world.get::<Footprint>(entity).copied()
}

/// First walkable cell on the footprint's immediate perimeter that the new
/// placement does not also block.
fn first_open_perimeter_cell(
    map: &GridMap,
    target: Footprint,
    blocked: &HashSet<GridPos>,
) -> Option<GridPos> {
    target
        .perimeter_cells()
        .into_iter()
        .find(|cell| map.is_walkable(*cell) && !blocked.contains(cell))
}

/// The nearest walkable cell outside `excluded`, searched by expanding
/// Chebyshev rings row-major over the whole map. Radius 0 first, so callers
/// may ask about the cell itself. A caller that accepts a placement over a
/// hidden occupant must reject before committing when this returns None:
/// leaving the unit on a cell that is about to block would entomb it on an
/// unwalkable start cell the route planner can never leave.
pub(crate) fn nearest_open_cell(
    map: &GridMap,
    cell: GridPos,
    excluded: &HashSet<GridPos>,
) -> Option<GridPos> {
    let limit = map.width().max(map.height());
    let open = |x: i32, y: i32| {
        let candidate = GridPos::new(x, y);
        (map.in_bounds(candidate) && map.is_walkable(candidate) && !excluded.contains(&candidate))
            .then_some(candidate)
    };
    for radius in 0_i32..=limit {
        if radius == 0 {
            if let Some(candidate) = open(cell.x, cell.y) {
                return Some(candidate);
            }
            continue;
        }
        let min_x = cell.x - radius;
        let max_x = cell.x + radius;
        let min_y = cell.y - radius;
        let max_y = cell.y + radius;
        for x in min_x..=max_x {
            if let Some(candidate) = open(x, min_y) {
                return Some(candidate);
            }
        }
        for y in (min_y + 1)..max_y {
            for x in [min_x, max_x] {
                if let Some(candidate) = open(x, y) {
                    return Some(candidate);
                }
            }
        }
        for x in min_x..=max_x {
            if let Some(candidate) = open(x, max_y) {
                return Some(candidate);
            }
        }
    }
    None
}

/// Advances construction one fixed tick: arrivals, construction/repair
/// advancement, completion grants and releases only. Arrivals transition
/// `ToConstruction → Constructing`, carrying the remembered gathering source.
/// Each site advances by `seconds × min(working builders, MAX_BUILDERS_PER_SITE)`
/// and clamps at its catalogue build time; workers still walking contribute
/// nothing. All completions are marked and granted exactly once before every
/// worker referencing a completed site — en route or working — is released in
/// stable `UnitId` order. Newly assigned workers do not advance until a later
/// tick. The whole-second worker sweep runs right after this in `step_tick`.
pub fn step_construction(world: &mut World, map: &GridMap, seconds: f32) {
    if !gameplay_active(world) {
        return;
    }
    // Arrival transitions happen before advancement so movement completion is
    // visible to construction in the same fixed tick.
    let mut arrivals = Vec::new();
    {
        let mut query = world.query::<(Entity, &WorkerTask, &SimPosition)>();
        for (entity, task, position) in query.iter(world) {
            if let WorkerTask::ToConstruction {
                building,
                slot,
                resume,
            } = task
                && worker_at_slot(position, *slot)
            {
                arrivals.push((entity, *building, *resume));
            }
        }
    }
    for (entity, building, resume) in arrivals {
        world
            .entity_mut(entity)
            .insert(WorkerTask::Constructing { building, resume });
        // Cell-based arrival counts the order as fulfilled even while its
        // final centre waypoint is still pending; drop the finished leg so
        // the builder does not keep walking to the waypoint past its slot.
        world.entity_mut(entity).remove::<MoveOrder>();
    }

    // The census is transient and derives every count from live tasks.
    let census = BuilderCensus::new(world);
    let mut buildings: Vec<(Entity, BuildingId, BuildingKind, TeamId, ConstructionState)> = {
        let mut query = world.query::<(Entity, &Building)>();
        query
            .iter(world)
            .map(|(entity, building)| {
                (
                    entity,
                    building.id,
                    building.kind,
                    building.team,
                    building.construction,
                )
            })
            .collect()
    };
    buildings.sort_by_key(|(_, id, _, _, _)| *id);

    let mut completions = Vec::new();
    let mut finished_repairs: HashSet<BuildingId> = HashSet::new();
    for (building_entity, id, kind, team, state) in buildings {
        if state.complete {
            if team != TeamId(1) || !repairable(kind) {
                continue;
            }
            let Some(health) = world.get::<Health>(building_entity).copied() else {
                continue;
            };
            if health.current >= health.max {
                if world.get::<RepairProgress>(building_entity).is_some() {
                    world.entity_mut(building_entity).remove::<RepairProgress>();
                }
                if census.assigned(team, id) > 0 {
                    finished_repairs.insert(id);
                }
                continue;
            }
            let working = census.working(team, id).min(MAX_BUILDERS_PER_SITE);
            if working == 0 {
                continue;
            }
            let mut progress = world
                .get::<RepairProgress>(building_entity)
                .map_or(0.0, |repair| repair.0)
                + REPAIR_HP_PER_BUILDER_SECOND * working as f32 * seconds;
            let hp_per_scrap = repair_hp_per_scrap(kind);
            let scrap_cost = Cost {
                scrap: 1,
                ..Cost::default()
            };
            let mut current = health.current;
            let mut failed_payment = false;
            while current < health.max && progress >= hp_per_scrap as f32 {
                if !try_spend(world, team, scrap_cost) {
                    failed_payment = true;
                    break;
                }
                progress -= hp_per_scrap as f32;
                current = current.saturating_add(hp_per_scrap).min(health.max);
            }
            if let Some(mut state) = world.get_mut::<Health>(building_entity) {
                state.current = current;
            }
            if failed_payment || current >= health.max {
                world.entity_mut(building_entity).remove::<RepairProgress>();
                finished_repairs.insert(id);
            } else {
                world
                    .entity_mut(building_entity)
                    .insert(RepairProgress(progress));
            }
            continue;
        }
        let working = census.working(team, id).min(MAX_BUILDERS_PER_SITE);
        if working == 0 {
            continue;
        }
        let build_seconds = building_spec(kind).build_seconds as f32;
        let progress = (state.progress_seconds + seconds * working as f32).min(build_seconds);
        if let Some(mut building) = world.get_mut::<Building>(building_entity) {
            building.construction.progress_seconds = progress;
        }
        if progress >= build_seconds {
            completions.push((building_entity, id, kind, team));
        }
    }

    if !completions.is_empty() || !finished_repairs.is_empty() {
        // Mark and grant every completion before any release, so grants happen
        // exactly once and a finishing worker cannot be handed to a site that
        // completes on the same tick.
        let mut released: HashSet<BuildingId> =
            completions.iter().map(|(_, id, _, _)| *id).collect();
        for (building_entity, _, kind, team) in completions {
            if let Some(mut building) = world.get_mut::<Building>(building_entity) {
                building.construction.complete = true;
            }
            world.entity_mut(building_entity).remove::<RebuiltGate>();
            grant_completion(world, building_entity, kind, team);
        }
        released.extend(finished_repairs);
        release_completed_sites(world, map, &released);
    }
}

/// Clears every construction assignment referencing a completed construction
/// or finished repair site, then releases each worker — walking or working —
/// to another site or its remembered gathering source in stable `UnitId`
/// order. Clearing all first frees the soon-replaced goals before the shared
/// reservation map is seeded.
fn release_completed_sites(world: &mut World, map: &GridMap, completed: &HashSet<BuildingId>) {
    let mut releases: Vec<(UnitId, Entity, TeamId, Option<ResourceId>)> = Vec::new();
    {
        let mut query = world.query::<(Entity, &WorkerTask, &Unit)>();
        for (entity, task, unit) in query.iter(world) {
            let resume = match task {
                WorkerTask::ToConstruction {
                    building, resume, ..
                }
                | WorkerTask::Constructing { building, resume }
                    if completed.contains(building) =>
                {
                    *resume
                }
                _ => continue,
            };
            releases.push((unit.id, entity, unit.team, resume));
        }
    }
    for (_, entity, _, _) in &releases {
        cancel_unit_activity(world, *entity);
    }
    let releases = releases
        .into_iter()
        .map(|(id, entity, team, resume)| (id, entity, team, resume, None));
    release_construction_batch(world, map, releases.collect());
}

/// Whole-second automatic Gate rebuild and worker staffing sweep, called right
/// after `step_construction` in `step_tick`. Checks `gameplay_active` itself
/// because lethal combat earlier in the same tick can end the match after
/// `sweep_due` was computed.
///
/// First, each lost city Gate cell in `LostGates` is tried once through
/// `place_building_site` if no unit of either team stands on the cell (real
/// positions, including fog-hidden enemies). Next, incomplete sites are visited
/// in stable `BuildingId` order: ordinary sites take idle workers only, while
/// an unstaffed [`RebuiltGate`] site calls idle workers then gatherers (up to
/// four) while preserving each gatherer's remembered deposit. Finally, damaged
/// Team-1 Walls and Gates take idle workers only while Scrap is available.
pub(crate) fn step_worker_sweep(world: &mut World, map: &mut GridMap) {
    if !gameplay_active(world) {
        return;
    }
    let lost_cells: Vec<GridPos> = world
        .get_resource::<LostGates>()
        .map(|lost| lost.0.clone())
        .unwrap_or_default();
    if !lost_cells.is_empty() {
        let city = starting_city_area();
        let unit_cells: HashSet<GridPos> = world
            .get_resource::<UnitIndex>()
            .map(|index| {
                index
                    .iter()
                    .filter_map(|(_, entity)| world.get::<SimPosition>(*entity))
                    .map(|position| map.world_to_cell(position.current))
                    .collect()
            })
            .unwrap_or_default();
        for cell in lost_cells {
            if !city.contains(cell) || unit_cells.contains(&cell) {
                continue;
            }
            let _ = place_building_site(world, map, TeamId(1), BuildingKind::Gate, cell, true);
        }
    }

    let construction_sites = incomplete_sites_in_id_order(world);
    let repair_sites = repair_sites_in_id_order(world);
    if construction_sites.is_empty() && repair_sites.is_empty() {
        return;
    }
    let mut census = BuilderCensus::new(world);
    let mut used_by_team: HashMap<TeamId, HashMap<GridPos, usize>> = HashMap::new();
    for (site, team, footprint, is_rebuilt_gate) in construction_sites {
        if !census.has_room(team, site) {
            continue;
        }
        // Only an unstaffed rebuilt Gate may call gatherers on later sweeps;
        // once a builder is assigned (or for any ordinary site), the sweep is
        // idle-only.
        let pull_gatherers = is_rebuilt_gate && census.assigned(team, site) == 0;
        for entity in auto_staff_candidates(world, team, footprint, !pull_gatherers) {
            if !census.has_room(team, site) {
                break;
            }
            // An earlier site in this same sweep may already have taken the
            // worker; never steal it back for a later site.
            let eligible = is_idle_worker(world, entity)
                || (pull_gatherers
                    && matches!(
                        world.get::<WorkerTask>(entity),
                        Some(
                            WorkerTask::ToSource { .. }
                                | WorkerTask::Gathering { .. }
                                | WorkerTask::ToDropoff { .. }
                        )
                    ));
            if !eligible {
                continue;
            }
            let used = used_by_team
                .entry(team)
                .or_insert_with(|| seed_assignment_reservations(world, map, team, &[]));
            let resume = resume_source(world, entity);
            let _ = assign_builder(world, map, entity, site, resume, used, &mut census);
        }
    }
    for (site, team, footprint) in repair_sites {
        if team_scrap(world, team) == 0 || !census.has_room(team, site) {
            continue;
        }
        for entity in auto_staff_candidates(world, team, footprint, true) {
            if !census.has_room(team, site) {
                break;
            }
            // An earlier site in this sweep may already have taken the worker;
            // gatherers stay on their loops (idle-only repair staffing).
            if !is_idle_worker(world, entity) {
                continue;
            }
            let used = used_by_team
                .entry(team)
                .or_insert_with(|| seed_assignment_reservations(world, map, team, &[]));
            let resume = resume_source(world, entity);
            let _ = assign_builder(world, map, entity, site, resume, used, &mut census);
        }
    }
}

fn team_scrap(world: &World, team: TeamId) -> u32 {
    world
        .get_resource::<TeamEconomy>()
        .and_then(|economy| economy.0.get(&team))
        .map_or(0, |state| state.stockpile.scrap)
}

/// Every incomplete site with its owner, footprint and whether it carries
/// [`RebuiltGate`], ordered by stable `BuildingId` — the sweep's deterministic
/// site order, unlike the `BuildingIndex` hash iteration order.
fn incomplete_sites_in_id_order(world: &World) -> Vec<(BuildingId, TeamId, Footprint, bool)> {
    let Some(index) = world.get_resource::<BuildingIndex>() else {
        return Vec::new();
    };
    let mut sites: Vec<(BuildingId, TeamId, Footprint, bool)> = index
        .iter()
        .filter_map(|(id, entity)| {
            let building = world.get::<Building>(*entity)?;
            if building.construction.complete {
                return None;
            }
            let rebuilt = world.get::<RebuiltGate>(*entity).is_some();
            Some((
                *id,
                building.team,
                *world.get::<Footprint>(*entity)?,
                rebuilt,
            ))
        })
        .collect();
    sites.sort_by_key(|(id, _, _, _)| *id);
    sites
}

/// Every completed, repairable, damaged Team-1 building with its owner and
/// footprint, ordered by stable `BuildingId` — the sweep's repair sites.
fn repair_sites_in_id_order(world: &World) -> Vec<(BuildingId, TeamId, Footprint)> {
    let Some(index) = world.get_resource::<BuildingIndex>() else {
        return Vec::new();
    };
    let mut sites: Vec<(BuildingId, TeamId, Footprint)> = index
        .iter()
        .filter_map(|(id, entity)| {
            let building = world.get::<Building>(*entity)?;
            if building.team != TeamId(1)
                || !building.construction.complete
                || !repairable(building.kind)
            {
                return None;
            }
            let health = world.get::<Health>(*entity)?;
            if health.current >= health.max {
                return None;
            }
            Some((*id, building.team, *world.get::<Footprint>(*entity)?))
        })
        .collect();
    sites.sort_by_key(|(id, _, _)| *id);
    sites
}

/// A worker has reached its stored slot when its current cell equals the slot.
/// Cell equality (not exact-center distance) absorbs post-arrival separation
/// nudges of up to `MAX_SEPARATION_STEP`.
pub(crate) fn worker_at_slot(position: &SimPosition, slot: GridPos) -> bool {
    position.current.x.floor() as i32 == slot.x && position.current.y.floor() as i32 == slot.y
}

fn grant_completion(world: &mut World, entity: Entity, kind: BuildingKind, team: TeamId) {
    if is_dropoff(kind) {
        world.entity_mut(entity).insert(Dropoff { team });
    }
    if building_spec(kind).combat.is_some() {
        world.entity_mut(entity).insert(AttackCooldown::default());
    }
    if is_producer(kind) {
        // Completed producers own their FIFO production queue from birth.
        world.entity_mut(entity).insert(ProductionQueue::default());
    }
}

pub fn spawn_completed_building(
    world: &mut World,
    map: &mut GridMap,
    team: TeamId,
    kind: BuildingKind,
    anchor: GridPos,
) -> BuildingId {
    // `GridMap::is_traversable_for` admits gates only for `TeamId(1)` — the
    // locked Team-1-only passage contract. Until the map learns per-team
    // gates, an authored gate for another team would seal cells its own
    // side can never cross; pin the only sane use at this API boundary.
    assert!(
        kind != BuildingKind::Gate || team == TeamId(1),
        "authored {kind:?} for {team:?}: Gate passage is Team-1-only"
    );
    let spec = building_spec(kind);
    let footprint = Footprint::new(anchor, spec.width, spec.height);
    let unit_cells: HashSet<GridPos> = world
        .get_resource::<UnitIndex>()
        .map(|index| {
            index
                .iter()
                .filter_map(|(_, entity)| world.get::<SimPosition>(*entity))
                .map(|position| map.world_to_cell(position.current))
                .collect()
        })
        .unwrap_or_default();
    for cell in footprint.cells() {
        assert!(
            map.is_walkable(cell) && !unit_cells.contains(&cell),
            "authored {kind:?} footprint cells must be legal and unoccupied: {cell:?}"
        );
    }

    let id = world.resource_mut::<IdAllocator>().allocate_building();
    claim_footprint_cells(world, map, kind, footprint);
    let entity = spawn_building(
        world,
        id,
        team,
        kind,
        footprint,
        ConstructionState {
            progress_seconds: 0.0,
            complete: true,
        },
    );
    grant_completion(world, entity, kind, team);
    id
}

#[cfg(test)]
mod tests;
