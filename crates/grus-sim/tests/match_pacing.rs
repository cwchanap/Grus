//! Shared scripted-player pacing journeys for HPA-1108.
//!
//! Both journeys drive the canonical `step_tick` through real
//! `apply_player_command` orders on `seed_survival` with the walled city
//! explored from the start. Run them in release with `--ignored
//! --nocapture` for the every-10-s timeline:
//!
//! ```text
//! cargo test -p grus-sim --release --locked --test match_pacing -- --ignored --nocapture
//! ```

use std::collections::{HashMap, HashSet, VecDeque};

use bevy::prelude::{Entity, World};
use grus_sim::catalog::{
    REINFORCEMENT_MAX_STEP, building_spec, excavation_cost_and_seconds, reinforcement_cost,
    repair_hp_per_scrap, repairable, room_spec, unit_spec,
};
use grus_sim::{
    Building, BuildingId, BuildingIndex, BuildingKind, Carry, CombatEvents, CombatTarget, Cost,
    Footprint, GridMap, GridPos, Health, LostGates, MapFixture, MatchPhase, MatchResult,
    MatchSession, MoveOrder, PlayerCommand, ProductionQueue, RESEARCH_TARGET_POINTS, RebuiltGate,
    RejectReason, ResourceId, ResourceIndex, ResourceKind, ResourceSource, ResourceStockpile,
    RoomKind, SIM_STEP_SECONDS, SimPosition, TeamEconomy, TeamId, Underground, Unit, UnitCommand,
    UnitCommandKind, UnitId, UnitIndex, UnitKind, VisibilityMap, WaveState, WorkerTask,
    active_phase, apply_player_command, building_unlocked, explore_area, population_cap,
    reinforcement_step, research_points, seed_survival, sorted_unit_ids, start_match,
    starting_city_area, step_tick,
};

const TEAM: TeamId = TeamId(1);
/// 0.05 s fixed ticks: every 200 ticks is 10 simulated seconds.
const TICKS_PER_TIMELINE: u64 = 200;
const SCRAP_PATIENCE_LIMIT: u32 = 10_000;
const MAX_SCRAP_ABOVE_SECONDS: f64 = 60.0;
const GREEDY_MIN_WIN_SECONDS: f64 = 2_280.0;
const GREEDY_MAX_WIN_SECONDS: f64 = 2_700.0;
/// Wave 16 must launch while the session is still Playing.
const REQUIRED_PLAYING_WAVE: u64 = 16;
/// The casual journey runs to Result or through the launch of wave 25.
const CASUAL_LAST_WAVE: u64 = 25;
/// Safety cap for a journey that never resolves (well past wave 25).
const TICK_CAP: u64 = 80_000;
/// Idle workers kept ready for the idle-only repair pass once training ends.
const IDLE_REPAIR_CREW: usize = 2;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Policy {
    /// Fill every completed L3+ slot with Labs and keep excavating deeper.
    Greedy,
    /// Stop at three L3 Labs, then one defensive purchase per wave interval.
    Casual,
}

/// `starting_wall_interior()` is the explored city square minus its one-cell
/// Wall/Gate ring.
fn starting_wall_interior() -> Footprint {
    let city = starting_city_area();
    Footprint::new(
        GridPos::new(city.anchor.x + 1, city.anchor.y + 1),
        city.width - 2,
        city.height - 2,
    )
}

fn cell_in(footprint: Footprint, cell: GridPos) -> bool {
    cell.x >= footprint.anchor.x
        && cell.x < footprint.anchor.x + i32::from(footprint.width)
        && cell.y >= footprint.anchor.y
        && cell.y < footprint.anchor.y + i32::from(footprint.height)
}

fn safe_sources(fixture: &MapFixture, kind: ResourceKind) -> Vec<ResourceId> {
    let safe = MapFixture::safe_source_ids(TEAM);
    fixture
        .resources
        .iter()
        .filter(|resource| resource.kind == kind && safe.contains(&resource.id))
        .map(|resource| resource.id)
        .collect()
}

/// Wave-16 launch evidence captured on the exact crossing tick: the session
/// phase and the completed Labs (level, kind) at that point in the journey.
#[derive(Clone, Debug, PartialEq, Eq)]
struct Wave16Checkpoint {
    playing: bool,
    completed_labs: Vec<(u32, RoomKind)>,
}

struct ScriptedRun {
    policy: Policy,
    fixture: MapFixture,
    map: GridMap,
    world: World,
    ticks: u64,
    t: f64,
    // Scripted player state.
    research_center: BuildingId,
    worker_target: u32,
    workers_committed: u32,
    assigned_workers: HashSet<UnitId>,
    gates: Vec<GridPos>,
    pending_initial_turrets: VecDeque<usize>,
    next_defense_gate: usize,
    scheduled_defense_purchases: u32,
    rebalanced: bool,
    idle_crew: Vec<UnitId>,
    reinforcement_steps_bought: u32,
    // Timeline measurements.
    initial_scrap_remaining: u32,
    purchase_scrap_spent: u64,
    restored_hp: u64,
    repair_scrap_spent: u64,
    above_scrap_ticks: u64,
    max_above_scrap_ticks: u64,
    wave_16_launch: Option<Wave16Checkpoint>,
}

impl ScriptedRun {
    fn new(policy: Policy) -> Self {
        let fixture = MapFixture::battlefield();
        let mut map = fixture.map.clone();
        let mut world = World::new();
        seed_survival(&mut world, &mut map, &fixture);

        world.insert_resource(VisibilityMap::default());
        explore_area(&mut world, &map, TEAM, starting_city_area());
        world.insert_resource(MatchSession {
            phase: MatchPhase::Start,
        });
        start_match(&mut world);
        assert_eq!(active_phase(&world), MatchPhase::Playing);

        let research_center = world
            .resource::<BuildingIndex>()
            .iter()
            .find_map(|(id, entity)| {
                let building = world.get::<Building>(*entity)?;
                (building.team == TEAM && building.kind == BuildingKind::ResearchCenter)
                    .then_some(*id)
            })
            .expect("the survival seed provides one Research Center");
        let worker_target = population_cap(&world, TEAM);
        assert_eq!(worker_target, 10, "the starting Research Center caps at 10");

        let mut gates = Vec::new();
        for (id, entity) in world.resource::<BuildingIndex>().iter() {
            let Some(building) = world.get::<Building>(*entity) else {
                continue;
            };
            if building.team == TEAM && building.kind == BuildingKind::Gate {
                let footprint = world.get::<Footprint>(*entity).expect("gate footprint");
                gates.push((*id, footprint.anchor));
            }
        }
        gates.sort_by_key(|(id, _)| *id);
        let gates: Vec<GridPos> = gates.into_iter().map(|(_, cell)| cell).collect();
        assert_eq!(gates.len(), 4, "the survival ring has four Gates");

        let workers = sorted_unit_ids(&world, TEAM, |unit| unit.kind == UnitKind::Worker);
        assert_eq!(workers.len(), 4, "the seed provides four starter Workers");
        let food_safe = safe_sources(&fixture, ResourceKind::Food);
        let coal_safe = safe_sources(&fixture, ResourceKind::Coal);
        let scrap_safe = safe_sources(&fixture, ResourceKind::Scrap);
        assert!(!food_safe.is_empty() && !coal_safe.is_empty() && scrap_safe.len() >= 2);
        let starting_orders = [
            (workers[0], food_safe[0]),
            (workers[1], coal_safe[0]),
            (workers[2], scrap_safe[0]),
            (workers[3], scrap_safe[1]),
        ];
        let mut assigned_workers = HashSet::new();
        for (worker, source) in starting_orders {
            let result = apply_player_command(
                &mut world,
                &mut map,
                PlayerCommand::Gather {
                    issuer: TEAM,
                    workers: vec![worker],
                    source,
                },
            );
            assert!(
                result.reject.is_none()
                    && result.rejected_units.is_empty()
                    && result.accepted_units == vec![worker],
                "starting Gather of {worker:?} at {source:?} rejected: {result:?}"
            );
            assigned_workers.insert(worker);
        }

        let initial_scrap_remaining = fixture
            .resources
            .iter()
            .filter(|resource| resource.kind == ResourceKind::Scrap)
            .map(|resource| resource.amount)
            .sum();

        Self {
            policy,
            fixture,
            map,
            world,
            ticks: 0,
            t: 0.0,
            research_center,
            worker_target,
            workers_committed: 4,
            assigned_workers,
            gates,
            pending_initial_turrets: VecDeque::from([0, 1, 2, 3, 0, 1, 2, 3]),
            next_defense_gate: 0,
            scheduled_defense_purchases: 0,
            rebalanced: false,
            idle_crew: Vec::new(),
            reinforcement_steps_bought: 0,
            initial_scrap_remaining,
            purchase_scrap_spent: 0,
            restored_hp: 0,
            repair_scrap_spent: 0,
            above_scrap_ticks: 0,
            max_above_scrap_ticks: 0,
            wave_16_launch: None,
        }
    }

    fn stockpile(&self) -> ResourceStockpile {
        self.world.resource::<TeamEconomy>().0[&TEAM].stockpile
    }

    fn underground(&self) -> Underground {
        self.world.resource::<Underground>().clone()
    }

    fn completed_lab_levels(&self) -> Vec<(u32, RoomKind)> {
        self.world
            .resource::<Underground>()
            .completed_rooms()
            .filter(|(_, room)| room.kind == RoomKind::Lab)
            .map(|(level, room)| (level, room.kind))
            .collect()
    }

    fn completed_labs(&self) -> usize {
        self.completed_lab_levels().len()
    }

    fn l3_labs_placed(&self) -> usize {
        let underground = self.world.resource::<Underground>();
        underground.levels.get(2).map_or(0, |level| {
            level
                .slots
                .iter()
                .filter(|slot| slot.as_ref().is_some_and(|room| room.kind == RoomKind::Lab))
                .count()
        })
    }

    /// Issues one real purchase command and checks that it was accepted, debited
    /// exactly its catalogue cost, and booked into the timeline's purchase spend.
    fn purchase(&mut self, command: PlayerCommand, cost: Cost, what: &str) {
        let before = self.stockpile();
        let result = apply_player_command(&mut self.world, &mut self.map, command);
        assert!(
            result.reject.is_none()
                && result.rejected_units.is_empty()
                && result.accepted_units.is_empty(),
            "t={:.1}s {what} rejected: {result:?}",
            self.t
        );
        let after = self.stockpile();
        assert_eq!(
            before.food.checked_sub(cost.food),
            Some(after.food),
            "{what} must debit exactly {} Food",
            cost.food
        );
        assert_eq!(
            before.scrap.checked_sub(cost.scrap),
            Some(after.scrap),
            "{what} must debit exactly {} Scrap",
            cost.scrap
        );
        assert_eq!(
            before.coal.checked_sub(cost.coal),
            Some(after.coal),
            "{what} must debit exactly {} Coal",
            cost.coal
        );
        assert_eq!(
            before.crystals.checked_sub(cost.crystals),
            Some(after.crystals),
            "{what} must debit exactly {} Crystals",
            cost.crystals
        );
        self.purchase_scrap_spent += u64::from(cost.scrap);
    }

    fn train_workers(&mut self) {
        if self.workers_committed >= self.worker_target {
            return;
        }
        // One Worker at a time, so the queue itself does not drain the Food
        // stockpile the scarcest-resource rule reads when each one spawns.
        let busy = self
            .world
            .get_resource::<BuildingIndex>()
            .and_then(|index| index.entity(self.research_center))
            .and_then(|entity| self.world.get::<ProductionQueue>(entity))
            .is_some_and(|queue| !queue.jobs.is_empty());
        if busy {
            return;
        }
        let cost = unit_spec(UnitKind::Worker).cost;
        if !self.stockpile().can_afford(cost) {
            return;
        }
        self.purchase(
            PlayerCommand::EnqueueUnit {
                issuer: TEAM,
                building: self.research_center,
                kind: UnitKind::Worker,
            },
            cost,
            "EnqueueUnit(Worker)",
        );
        self.workers_committed += 1;
    }

    fn gather_to_safe_source(&mut self, worker: UnitId, kind: ResourceKind) -> bool {
        let safe = safe_sources(&self.fixture, kind);
        let mut candidates: Vec<(u32, ResourceId)> = safe
            .into_iter()
            .filter_map(|source| {
                let remaining = self
                    .world
                    .get_resource::<ResourceIndex>()?
                    .entity(source)
                    .and_then(|entity| self.world.get::<ResourceSource>(entity))
                    .filter(|state| state.remaining > 0)
                    .map(|state| state.remaining)?;
                Some((remaining, source))
            })
            .collect();
        candidates.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
        for (_, source) in candidates {
            let result = apply_player_command(
                &mut self.world,
                &mut self.map,
                PlayerCommand::Gather {
                    issuer: TEAM,
                    workers: vec![worker],
                    source,
                },
            );
            if result.reject.is_none()
                && result.rejected_units.is_empty()
                && result.accepted_units == vec![worker]
            {
                return true;
            }
            match result.reject {
                Some(RejectReason::Crowded | RejectReason::Unreachable) => continue,
                Some(other) => {
                    panic!("Gather of worker {worker:?} at {source:?} rejected: {other:?}")
                }
                None => panic!("partial Gather result for {worker:?}: {result:?}"),
            }
        }
        false
    }

    /// Sends a freshly spawned Worker to the live safe source of the scarcest
    /// resource (lowest stockpile, Food then Scrap then Coal on ties).
    fn assign_new_worker(&mut self, worker: UnitId) -> bool {
        let stockpile = self.stockpile();
        let mut kinds = [
            (ResourceKind::Food, stockpile.food),
            (ResourceKind::Scrap, stockpile.scrap),
            (ResourceKind::Coal, stockpile.coal),
        ];
        kinds.sort_by_key(|(_, amount)| *amount);
        for (kind, _) in kinds {
            if self.gather_to_safe_source(worker, kind) {
                return true;
            }
        }
        false
    }

    fn worker_gathering_kind(&self, worker: UnitId) -> Option<ResourceKind> {
        let entity = self.world.get_resource::<UnitIndex>()?.entity(worker)?;
        let source = match self.world.get::<WorkerTask>(entity)? {
            WorkerTask::ToSource { source, .. }
            | WorkerTask::Gathering { source }
            | WorkerTask::ToDropoff { source, .. } => *source,
            _ => return None,
        };
        self.world
            .get_resource::<ResourceIndex>()?
            .entity(source)
            .and_then(|entity| self.world.get::<ResourceSource>(entity))
            .map(|state| state.kind)
    }

    fn worker_carry_empty(&self, worker: UnitId) -> bool {
        self.world
            .get_resource::<UnitIndex>()
            .and_then(|index| index.entity(worker))
            .and_then(|entity| self.world.get::<Carry>(entity))
            .is_some_and(|carry| matches!(carry, Carry::Empty))
    }

    fn stop_worker(&mut self, worker: UnitId) {
        let result = apply_player_command(
            &mut self.world,
            &mut self.map,
            PlayerCommand::Units(UnitCommand {
                issuer: TEAM,
                units: vec![worker],
                kind: UnitCommandKind::Stop,
            }),
        );
        assert!(
            result.reject.is_none()
                && result.rejected_units.is_empty()
                && result.accepted_units == vec![worker],
            "Stop for repair crew rejected: {result:?}"
        );
    }

    /// Once training stops draining Food, move excess trainees onto the
    /// long-run roles: Food 1, Coal 2, Scrap 5 and two idle workers for the
    /// idle-only repair pass. Without this, the training Food drain makes
    /// raw-stock scarcity send every trainee to Food and leaves Scrap
    /// starved for the rest of the match.
    fn rebalance_after_training(&mut self) {
        if self.rebalanced || self.workers_committed < self.worker_target {
            return;
        }
        let workers = sorted_unit_ids(&self.world, TEAM, |unit| unit.kind == UnitKind::Worker);
        if workers.len() < self.worker_target as usize {
            return;
        }
        const QUOTA: [(ResourceKind, usize); 3] = [
            (ResourceKind::Scrap, 5),
            (ResourceKind::Coal, 2),
            (ResourceKind::Food, 1),
        ];
        let mut counts: HashMap<ResourceKind, usize> = HashMap::new();
        let mut movable = Vec::new();
        for &worker in &workers {
            if self.idle_crew.contains(&worker) {
                continue;
            }
            let Some(kind) = self.worker_gathering_kind(worker) else {
                movable.push(worker);
                continue;
            };
            let quota = QUOTA
                .iter()
                .find_map(|(candidate, quota)| (*candidate == kind).then_some(*quota))
                .unwrap_or(0);
            let count = counts.entry(kind).or_default();
            if *count < quota {
                *count += 1;
            } else {
                movable.push(worker);
            }
        }
        let need_crew = IDLE_REPAIR_CREW.saturating_sub(self.idle_crew.len());
        if need_crew > 0 {
            let mut chosen: Vec<UnitId> = Vec::new();
            movable.retain(|&worker| {
                if chosen.len() < need_crew && self.worker_carry_empty(worker) {
                    chosen.push(worker);
                    false
                } else {
                    true
                }
            });
            if chosen.len() < need_crew {
                let extra = need_crew - chosen.len();
                let drained: Vec<UnitId> = movable.iter().copied().take(extra).collect();
                movable.retain(|worker| !drained.contains(worker));
                chosen.extend(drained);
            }
            for worker in chosen {
                self.stop_worker(worker);
                self.idle_crew.push(worker);
            }
        }
        for worker in movable {
            if self.idle_crew.contains(&worker) {
                continue;
            }
            let Some((kind, _)) = QUOTA
                .iter()
                .find(|(kind, quota)| counts.get(kind).copied().unwrap_or(0) < *quota)
                .copied()
            else {
                break;
            };
            if self.gather_to_safe_source(worker, kind) {
                *counts.entry(kind).or_default() += 1;
            }
        }
        let remaining: usize = QUOTA
            .iter()
            .map(|(kind, quota)| quota.saturating_sub(counts.get(kind).copied().unwrap_or(0)))
            .sum();
        if remaining == 0 && self.idle_crew.len() >= IDLE_REPAIR_CREW {
            self.rebalanced = true;
        }
    }

    fn assign_new_workers(&mut self) {
        let workers = sorted_unit_ids(&self.world, TEAM, |unit| unit.kind == UnitKind::Worker);
        for worker in workers {
            if self.assigned_workers.contains(&worker) {
                continue;
            }
            if self.assign_new_worker(worker) {
                self.assigned_workers.insert(worker);
            }
        }
        self.rebalance_after_training();
    }

    /// Nearest legal footprint inside the city interior to `gate_cell`: 2×2
    /// tower cells must be in-bounds, walkable and free of every live unit cell
    /// or claimed move goal (the placement validator's observable occupancy).
    fn tower_anchor(&self, gate_cell: GridPos, kind: BuildingKind) -> GridPos {
        let spec = building_spec(kind);
        let interior = starting_wall_interior();
        let mut occupied: HashSet<GridPos> = HashSet::new();
        if let Some(index) = self.world.get_resource::<UnitIndex>() {
            for (_, entity) in index.iter() {
                if let Some(position) = self.world.get::<SimPosition>(*entity) {
                    occupied.insert(self.map.world_to_cell(position.current));
                }
                if let Some(order) = self.world.get::<MoveOrder>(*entity) {
                    occupied.insert(order.goal);
                }
            }
        }
        let gate_center = self.map.cell_center(gate_cell);
        // Keep at least one in-interior approach cell of the Gate free so
        // its confined repair builders can still reach it after placement.
        let gate_approach: Vec<GridPos> = Footprint::new(gate_cell, 1, 1)
            .perimeter_cells()
            .into_iter()
            .filter(|cell| cell_in(interior, *cell))
            .collect();
        let max_x = interior.anchor.x + i32::from(interior.width) - i32::from(spec.width);
        let max_y = interior.anchor.y + i32::from(interior.height) - i32::from(spec.height);
        let mut candidates = Vec::new();
        for y in interior.anchor.y..=max_y {
            for x in interior.anchor.x..=max_x {
                let footprint = Footprint::new(GridPos::new(x, y), spec.width, spec.height);
                let cells = footprint.cells();
                let usable = cells
                    .iter()
                    .all(|cell| self.map.is_walkable(*cell) && !occupied.contains(cell));
                if !usable {
                    continue;
                }
                let keeps_approach = gate_approach
                    .iter()
                    .any(|cell| !cells.contains(cell) && self.map.is_walkable(*cell));
                if !keeps_approach {
                    continue;
                }
                let distance = footprint
                    .closest_point(gate_center)
                    .distance_squared(gate_center);
                candidates.push((distance, x, y));
            }
        }
        candidates.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)).then(a.2.cmp(&b.2)));
        let (_, x, y) = candidates
            .into_iter()
            .next()
            .expect("a legal tower footprint exists inside the city interior");
        GridPos::new(x, y)
    }

    fn place_pending_initial_turrets(&mut self) {
        let cost = building_spec(BuildingKind::GunTurret).cost;
        // Once the three Labs are down, a casual run keeps the Gun Turret
        // price in reserve for the next wave-interval defensive purchase.
        let reserve = if self.policy == Policy::Casual && self.completed_labs() >= 3 {
            cost.scrap
        } else {
            0
        };
        while let Some(&gate_index) = self.pending_initial_turrets.front() {
            let stockpile = self.stockpile();
            if !stockpile.can_afford(cost) || stockpile.scrap < cost.scrap + reserve {
                break;
            }
            let gate_cell = self.gates[gate_index];
            let anchor = self.tower_anchor(gate_cell, BuildingKind::GunTurret);
            self.purchase(
                PlayerCommand::PlaceBuilding {
                    issuer: TEAM,
                    kind: BuildingKind::GunTurret,
                    anchor,
                },
                cost,
                "PlaceBuilding(GunTurret)",
            );
            self.pending_initial_turrets.pop_front();
        }
    }

    fn underground_purchases(&mut self) {
        let underground = self.underground();
        if underground.depth() >= 3 && underground.levels[2].slots[0].is_none() {
            let cost = room_spec(RoomKind::GeothermalTap).cost;
            if self.stockpile().can_afford(cost) {
                self.purchase(
                    PlayerCommand::BuildRoom {
                        issuer: TEAM,
                        level: 3,
                        slot: 0,
                        kind: RoomKind::GeothermalTap,
                    },
                    cost,
                    "BuildRoom(GeothermalTap)",
                );
            }
            // The L3 Tap is always built before any Lab.
            return;
        }

        let underground = self.underground();
        let lab_cost = room_spec(RoomKind::Lab).cost;
        let l3_labs = self.l3_labs_placed();
        let mut placed_l3_labs = l3_labs;
        for level in 3..=underground.depth() {
            for slot in 0..grus_sim::catalog::ROOM_SLOTS_PER_LEVEL as u8 {
                if level == 3 && slot == 0 {
                    continue;
                }
                if underground.levels[(level - 1) as usize].slots[slot as usize].is_some() {
                    continue;
                }
                if self.policy == Policy::Casual && placed_l3_labs >= 3 {
                    break;
                }
                if !self.stockpile().can_afford(lab_cost) {
                    return;
                }
                self.purchase(
                    PlayerCommand::BuildRoom {
                        issuer: TEAM,
                        level,
                        slot,
                        kind: RoomKind::Lab,
                    },
                    lab_cost,
                    "BuildRoom(Lab)",
                );
                if level == 3 {
                    placed_l3_labs += 1;
                }
            }
        }

        let underground = self.underground();
        let can_dig = underground.excavation.is_none()
            && match self.policy {
                Policy::Greedy => true,
                Policy::Casual => underground.depth() < 3,
            };
        if !can_dig {
            return;
        }
        let target = underground.excavation_target();
        let (cost, _) = excavation_cost_and_seconds(target);
        if self.stockpile().can_afford(cost) {
            self.purchase(PlayerCommand::Excavate { issuer: TEAM }, cost, "Excavate");
        }
    }

    /// GRUS-45: the casual policy spends spare Scrap on the city
    /// reinforcement, but only what is left after the reserve its next
    /// scheduled tower needs. The research-greedy policy never buys steps.
    fn buy_reinforcement_step(&mut self) {
        if self.policy != Policy::Casual
            || reinforcement_step(&self.world) >= REINFORCEMENT_MAX_STEP
        {
            return;
        }
        let price = reinforcement_cost(reinforcement_step(&self.world) + 1);
        let reserve = if self.completed_labs() >= 3 {
            building_spec(BuildingKind::GunTurret).cost.scrap
        } else {
            0
        };
        let stockpile = self.stockpile();
        if !stockpile.can_afford(price) || stockpile.scrap < price.scrap + reserve {
            return;
        }
        let step = reinforcement_step(&self.world) + 1;
        self.purchase(
            PlayerCommand::Reinforce { issuer: TEAM },
            price,
            "Reinforce",
        );
        self.reinforcement_steps_bought += 1;
        eprintln!(
            "match-pacing[{:?}] reinforce step={step} t={:.1}s scrap={} food={} coal={}",
            self.policy,
            self.t,
            self.stockpile().scrap,
            self.stockpile().food,
            self.stockpile().coal
        );
    }

    fn scripted_before_tick(&mut self) {
        self.train_workers();
        if self.completed_labs() > 0 {
            self.place_pending_initial_turrets();
            if !self.pending_initial_turrets.is_empty() {
                // Save Scrap for the shared Gate defenses before further growth.
                return;
            }
        }
        self.underground_purchases();
        self.buy_reinforcement_step();
    }

    fn scheduled_defense_purchase(&mut self) {
        let gate_index = self.next_defense_gate % self.gates.len();
        self.next_defense_gate += 1;
        let gate_cell = self.gates[gate_index];
        let stockpile = self.stockpile();
        let kind = if building_unlocked(&self.world, BuildingKind::CrystalLance)
            && stockpile.can_afford(building_spec(BuildingKind::CrystalLance).cost)
        {
            BuildingKind::CrystalLance
        } else if building_unlocked(&self.world, BuildingKind::FlameTower)
            && stockpile.can_afford(building_spec(BuildingKind::FlameTower).cost)
        {
            BuildingKind::FlameTower
        } else {
            BuildingKind::GunTurret
        };
        let cost = building_spec(kind).cost;
        // Reinforcement soaks the spare Scrap a reinforced-city pool used to
        // keep, so the unguarded fallback can arrive on a stockpile repairs
        // have already drained; skip the wave's tower instead of charging one
        // the sim must refuse.
        if !stockpile.can_afford(cost) {
            return;
        }
        let anchor = self.tower_anchor(gate_cell, kind);
        self.purchase(
            PlayerCommand::PlaceBuilding {
                issuer: TEAM,
                kind,
                anchor,
            },
            cost,
            "scheduled defensive PlaceBuilding",
        );
        self.scheduled_defense_purchases += 1;
    }

    fn scripted_after_tick(&mut self, wave_before: u64, wave_after: u64, phase_after: MatchPhase) {
        self.assign_new_workers();
        if self.policy == Policy::Casual
            && phase_after == MatchPhase::Playing
            && self.completed_labs() >= 3
        {
            for _ in wave_before..wave_after {
                self.scheduled_defense_purchase();
            }
        }
    }

    fn wall_gate_health(&self) -> HashMap<BuildingId, (BuildingKind, u32)> {
        let mut health = HashMap::new();
        let Some(index) = self.world.get_resource::<BuildingIndex>() else {
            return health;
        };
        for (id, entity) in index.iter() {
            let Some(building) = self.world.get::<Building>(*entity) else {
                continue;
            };
            if building.team != TEAM
                || !building.construction.complete
                || !repairable(building.kind)
            {
                continue;
            }
            let Some(state) = self.world.get::<Health>(*entity) else {
                continue;
            };
            health.insert(*id, (building.kind, state.current));
        }
        health
    }

    /// Harness HP gain measured as net change plus this tick's recorded combat
    /// damage — exact even when one tick both damages and repairs a building.
    fn measure_repair(&mut self, before: &HashMap<BuildingId, (BuildingKind, u32)>) {
        let after = self.wall_gate_health();
        let mut damage: HashMap<BuildingId, u32> = HashMap::new();
        if let Some(events) = self.world.get_resource::<CombatEvents>() {
            for event in &events.0 {
                if let CombatTarget::Building(id) = event.target {
                    *damage.entry(id).or_default() += event.damage;
                }
            }
        }
        for (id, (kind, before_hp)) in before {
            let Some((_, after_hp)) = after.get(id) else {
                continue;
            };
            let dealt = damage.get(id).copied().unwrap_or(0);
            let restored =
                (i64::from(*after_hp) - i64::from(*before_hp) + i64::from(dealt)).max(0) as u64;
            if restored == 0 {
                continue;
            }
            self.restored_hp += restored;
            let hp_per_scrap = u64::from(repair_hp_per_scrap(*kind));
            // The sim charges 1 Scrap per chunk before clamping the final
            // chunk to max HP, so a partial chunk is still a full payment.
            self.repair_scrap_spent += restored.div_ceil(hp_per_scrap);
        }
    }

    fn worker_summary(&self) -> String {
        let mut food = 0;
        let mut scrap = 0;
        let mut coal = 0;
        let mut repair = 0;
        let mut building = 0;
        let mut idle = 0;
        let mut other = 0;
        if let Some(index) = self.world.get_resource::<UnitIndex>() {
            for (_, entity) in index.iter() {
                let Some(unit) = self.world.get::<Unit>(*entity) else {
                    continue;
                };
                if unit.team != TEAM || unit.kind != UnitKind::Worker {
                    continue;
                }
                match self.world.get::<WorkerTask>(*entity) {
                    Some(
                        WorkerTask::ToSource { source, .. }
                        | WorkerTask::Gathering { source }
                        | WorkerTask::ToDropoff { source, .. },
                    ) => {
                        let kind = self
                            .world
                            .get_resource::<ResourceIndex>()
                            .and_then(|index| index.entity(*source))
                            .and_then(|source_entity| {
                                self.world.get::<ResourceSource>(source_entity)
                            })
                            .map(|state| state.kind);
                        match kind {
                            Some(ResourceKind::Food) => food += 1,
                            Some(ResourceKind::Scrap) => scrap += 1,
                            Some(ResourceKind::Coal) => coal += 1,
                            None => other += 1,
                        }
                    }
                    Some(
                        WorkerTask::ToConstruction {
                            building: target, ..
                        }
                        | WorkerTask::Constructing {
                            building: target, ..
                        },
                    ) => {
                        let repairing = self
                            .world
                            .get_resource::<BuildingIndex>()
                            .and_then(|index| index.entity(*target))
                            .and_then(|entity| self.world.get::<Building>(entity))
                            .is_some_and(|state| {
                                state.construction.complete && repairable(state.kind)
                            });
                        if repairing {
                            repair += 1;
                        } else {
                            building += 1;
                        }
                    }
                    Some(WorkerTask::Idle) => idle += 1,
                    None => other += 1,
                }
            }
        }
        format!(
            "food={food} coal={coal} scrap={scrap} repair={repair} build={building} idle={idle} other={other}"
        )
    }

    fn repair_task_kind(&self, entity: Entity) -> Option<BuildingKind> {
        let building = match self.world.get::<WorkerTask>(entity)? {
            WorkerTask::ToConstruction { building, .. }
            | WorkerTask::Constructing { building, .. } => *building,
            _ => return None,
        };
        let building_entity = self
            .world
            .get_resource::<BuildingIndex>()?
            .entity(building)?;
        let state = self.world.get::<Building>(building_entity)?;
        let confined = (state.construction.complete && repairable(state.kind))
            || (!state.construction.complete
                && self.world.get::<RebuiltGate>(building_entity).is_some());
        confined.then_some(state.kind)
    }

    fn repair_builder_ids(&self) -> Vec<UnitId> {
        let mut ids = Vec::new();
        let Some(index) = self.world.get_resource::<UnitIndex>() else {
            return ids;
        };
        for (id, entity) in index.iter() {
            let Some(unit) = self.world.get::<Unit>(*entity) else {
                continue;
            };
            if unit.team != TEAM || unit.kind != UnitKind::Worker {
                continue;
            }
            if self.repair_task_kind(*entity).is_some() {
                ids.push(*id);
            }
        }
        ids.sort_unstable();
        ids.dedup();
        ids
    }

    fn repair_builder_cells(&self) -> Vec<GridPos> {
        let mut cells = Vec::new();
        let Some(index) = self.world.get_resource::<UnitIndex>() else {
            return cells;
        };
        for (_, entity) in index.iter() {
            let Some(unit) = self.world.get::<Unit>(*entity) else {
                continue;
            };
            if unit.team != TEAM || unit.kind != UnitKind::Worker {
                continue;
            }
            if self.repair_task_kind(*entity).is_none() {
                continue;
            }
            if let Some(position) = self.world.get::<SimPosition>(*entity) {
                cells.push(self.map.world_to_cell(position.current));
            }
        }
        cells.sort_by_key(|cell| (cell.x, cell.y));
        cells.dedup();
        cells
    }

    fn assert_repair_builders_confined(&self, tracked_ids: &[UnitId]) {
        let interior = starting_wall_interior();
        for cell in self.repair_builder_cells() {
            assert!(
                cell_in(interior, cell),
                "repair builder left the city interior at {cell:?} (interior {interior:?})"
            );
        }
        if let Some(index) = self.world.get_resource::<UnitIndex>() {
            for id in tracked_ids {
                let Some(entity) = index.entity(*id) else {
                    continue;
                };
                let Some(position) = self.world.get::<SimPosition>(entity) else {
                    continue;
                };
                let cell = self.map.world_to_cell(position.current);
                assert!(
                    cell_in(interior, cell),
                    "released repair builder {id:?} left the city interior at {cell:?} (interior {interior:?})"
                );
            }
        }
    }

    fn scrap_remaining_in_deposits(&self) -> u32 {
        let mut remaining = 0_u32;
        if let Some(index) = self.world.get_resource::<ResourceIndex>() {
            for (_, entity) in index.iter() {
                if let Some(source) = self.world.get::<ResourceSource>(*entity)
                    && source.kind == ResourceKind::Scrap
                {
                    remaining = remaining.saturating_add(source.remaining);
                }
            }
        }
        remaining
    }

    fn track_scrap_patience(&mut self) {
        if self.stockpile().scrap > SCRAP_PATIENCE_LIMIT {
            self.above_scrap_ticks += 1;
            self.max_above_scrap_ticks = self.max_above_scrap_ticks.max(self.above_scrap_ticks);
        } else {
            self.above_scrap_ticks = 0;
        }
    }

    fn tick(&mut self) {
        self.scripted_before_tick();
        let wave_before = self.world.resource::<WaveState>().next_wave;
        let health_before = self.wall_gate_health();
        let repair_before = self.repair_builder_ids();

        step_tick(&mut self.world, &mut self.map, SIM_STEP_SECONDS);
        self.ticks += 1;
        self.t += f64::from(SIM_STEP_SECONDS);

        let phase_after = active_phase(&self.world);
        let wave_after = self.world.resource::<WaveState>().next_wave;
        self.measure_repair(&health_before);
        if self.wave_16_launch.is_none()
            && wave_before <= REQUIRED_PLAYING_WAVE
            && wave_after > REQUIRED_PLAYING_WAVE
        {
            self.wave_16_launch = Some(Wave16Checkpoint {
                playing: phase_after == MatchPhase::Playing,
                completed_labs: self.completed_lab_levels(),
            });
        }
        self.scripted_after_tick(wave_before, wave_after, phase_after);
        self.assert_repair_builders_confined(&repair_before);
        self.track_scrap_patience();

        if self.ticks.is_multiple_of(TICKS_PER_TIMELINE) {
            self.print_timeline("periodic");
        }
    }

    fn print_timeline(&self, label: &str) {
        let wave = *self.world.resource::<WaveState>();
        let stockpile = self.stockpile();
        let research_pct = research_points(&self.world) / f64::from(RESEARCH_TARGET_POINTS) * 100.0;
        let gathered_scrap = self
            .initial_scrap_remaining
            .saturating_sub(self.scrap_remaining_in_deposits());
        let gate_hp: Vec<String> = self
            .gates
            .iter()
            .map(|cell| {
                let health = self
                    .world
                    .get_resource::<BuildingIndex>()
                    .and_then(|index| {
                        index.iter().find_map(|(_, entity)| {
                            let building = self.world.get::<Building>(*entity)?;
                            let footprint = self.world.get::<Footprint>(*entity)?;
                            (building.team == TEAM
                                && building.kind == BuildingKind::Gate
                                && footprint.anchor == *cell)
                                .then(|| self.world.get::<Health>(*entity))
                                .flatten()
                        })
                    });
                match health {
                    Some(health) => {
                        format!("({},{})={}/{}", cell.x, cell.y, health.current, health.max)
                    }
                    None => format!("({},{}) LOST", cell.x, cell.y),
                }
            })
            .collect();
        let lost_cells = self
            .world
            .get_resource::<LostGates>()
            .map(|lost| lost.0.clone())
            .unwrap_or_default();
        let repair_cells = self.repair_builder_cells();
        let core_hp = self
            .world
            .get_resource::<BuildingIndex>()
            .and_then(|index| index.entity(self.research_center))
            .and_then(|entity| self.world.get::<Health>(entity))
            .map_or(0, |health| health.current);
        eprintln!(
            "match-pacing[{:?}] {label} t={:.1}s wave_next={} wave_elapsed={:.1}s research={:.1}% core={} food={} coal={} scrap={} scrap_gathered={} scrap_purchases={} scrap_repair={} gate_hp=[{}] lost_gates={} lost_cells={:?} repair_cells={:?} workers=[{}]",
            self.policy,
            self.t,
            wave.next_wave,
            wave.elapsed,
            research_pct,
            core_hp,
            stockpile.food,
            stockpile.coal,
            stockpile.scrap,
            gathered_scrap,
            self.purchase_scrap_spent,
            self.repair_scrap_spent,
            gate_hp.join(" "),
            lost_cells.len(),
            lost_cells,
            repair_cells,
            self.worker_summary()
        );
    }
}

#[test]
#[ignore = "long release pacing journey; run with --release -- --ignored --nocapture"]
fn research_greedy_wins_in_window() {
    let mut run = ScriptedRun::new(Policy::Greedy);
    for _ in 0..TICK_CAP {
        run.tick();
        if matches!(active_phase(&run.world), MatchPhase::Result(_)) {
            break;
        }
    }
    run.print_timeline("final");
    let phase = active_phase(&run.world);
    assert_eq!(
        phase,
        MatchPhase::Result(MatchResult(TEAM)),
        "research-greedy journey did not reach Victory (stopped at {phase:?}, t={:.2} s)",
        run.t
    );
    assert!(
        (GREEDY_MIN_WIN_SECONDS..=GREEDY_MAX_WIN_SECONDS).contains(&run.t),
        "research-greedy Victory at {:.2} s is outside the {GREEDY_MIN_WIN_SECONDS:.0}–{GREEDY_MAX_WIN_SECONDS:.0} s window",
        run.t
    );
}

#[test]
#[ignore = "long release pacing journey; run with --release -- --ignored --nocapture"]
fn three_lab_casual_reaches_late_waves() {
    let mut run = ScriptedRun::new(Policy::Casual);
    for _ in 0..TICK_CAP {
        run.tick();
        let phase = active_phase(&run.world);
        let next_wave = run.world.resource::<WaveState>().next_wave;
        if matches!(phase, MatchPhase::Result(_)) || next_wave > CASUAL_LAST_WAVE {
            break;
        }
    }
    run.print_timeline("final");
    let phase = active_phase(&run.world);
    let next_wave = run.world.resource::<WaveState>().next_wave;
    assert!(
        matches!(phase, MatchPhase::Result(_)) || next_wave > CASUAL_LAST_WAVE,
        "casual journey hit the {TICK_CAP}-tick safety cap before Result or wave {CASUAL_LAST_WAVE} \
         (phase {phase:?}, next_wave {next_wave}, t={:.1} s)",
        run.t
    );

    let wave_16 = run
        .wave_16_launch
        .as_ref()
        .expect("the casual journey never crossed the launch of wave 16");
    assert!(
        wave_16.playing,
        "the session must be Playing on the tick wave 16 launches"
    );
    assert_eq!(
        wave_16.completed_labs.len(),
        3,
        "wave 16 must launch with exactly three completed Labs, got {:?}",
        wave_16.completed_labs
    );
    assert!(
        wave_16
            .completed_labs
            .iter()
            .all(|(level, kind)| *level == 3 && *kind == RoomKind::Lab),
        "all three Labs completed by wave 16 must be on L3, got {:?}",
        wave_16.completed_labs
    );
    eprintln!(
        "casual wave-16 checkpoint: playing={} completed_labs={:?}",
        wave_16.playing, wave_16.completed_labs
    );
    let completed_labs = run.completed_lab_levels();
    assert_eq!(
        completed_labs.len(),
        3,
        "the casual journey must stop at exactly three completed Labs, got {completed_labs:?}"
    );
    assert!(
        completed_labs
            .iter()
            .all(|(level, kind)| *level == 3 && *kind == RoomKind::Lab),
        "all three completed Labs must be on L3, got {completed_labs:?}"
    );
    assert!(
        run.scheduled_defense_purchases > 0,
        "the casual journey must have scheduled defensive purchases after the three Labs"
    );
    assert!(
        run.reinforcement_steps_bought >= 1,
        "the casual journey must buy at least one reinforcement step, bought {}",
        run.reinforcement_steps_bought
    );
    assert!(
        run.restored_hp > 0,
        "automatic repair must restore building HP at least once"
    );
    let max_above_seconds = run.max_above_scrap_ticks as f64 * f64::from(SIM_STEP_SECONDS);
    assert!(
        max_above_seconds < MAX_SCRAP_ABOVE_SECONDS,
        "Scrap stayed above {SCRAP_PATIENCE_LIMIT} for {max_above_seconds:.2} continuous simulated seconds"
    );
}
